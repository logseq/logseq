(ns logseq.api.db-based.cli
  "API fns for CLI"
  (:require [clojure.string :as string]
            [clojure.walk :as walk]
            [frontend.handler.ui :as ui-handler]
            [frontend.modules.outliner.op :as outliner-op]
            [frontend.modules.outliner.ui :as ui-outliner-tx]
            [frontend.state :as state]
            [logseq.api.db-based.util :as api-util]
            [logseq.common.config :as common-config]
            [logseq.db.sqlite.util :as sqlite-util]
            [promesa.core :as p]))

(defn list-tags
  [options]
  (p/let [resp (state/<invoke-db-worker :thread-api/api-list-tags
                                        (state/get-current-repo)
                                        (js->clj options :keywordize-keys true))]
    (clj->js resp)))

(defn list-properties
  [options]
  (p/let [resp (state/<invoke-db-worker :thread-api/api-list-properties
                                        (state/get-current-repo)
                                        (js->clj options :keywordize-keys true))]
    (clj->js resp)))

(defn list-pages
  [options]
  (p/let [resp (state/<invoke-db-worker :thread-api/api-list-pages
                                        (state/get-current-repo)
                                        (js->clj options :keywordize-keys true))]
    (clj->js resp)))

(defn get-page-data
  "Like get_page_blocks_tree but for API clients."
  [page-title]
  (p/let [resp (state/<invoke-db-worker :thread-api/api-get-page-data (state/get-current-repo) page-title)]
    (if resp
      (clj->js (walk/postwalk (fn [value] (if (uuid? value) (str value) value)) resp))
      #js {:error (str "Page " (pr-str page-title) " not found")})))

(defn upsert-nodes
  "Given a list of API operations, batch imports with resulting EDN data"
  [operations options*]
  (p/let [ops (js->clj operations :keywordize-keys true)
          {:keys [dry-run] :as options} (js->clj options* :keywordize-keys true)
          edn-data (state/<invoke-db-worker :thread-api/api-build-upsert-nodes-edn (state/get-current-repo) ops)
          {:keys [error]} (when-not dry-run
                            (ui-outliner-tx/transact!
                             {:outliner-op :batch-import-edn}
                             (outliner-op/batch-import-edn! edn-data {:validate-scope :tx})))]
    (when error (throw (ex-info error {})))
    (ui-handler/re-render-root!)
    (api-util/summarize-upsert-operations ops options)))

(defn insert-block-tree
  "Inserts a tree of blocks at a position relative to a target block or page,
  in one transaction. Returns the created blocks as a tree with their uuids."
  [args* options*]
  (p/let [args (js->clj args* :keywordize-keys true)
          {:keys [dry-run]} (js->clj options* :keywordize-keys true)
          {:keys [pages inserts] tree :blocks} (state/<invoke-db-worker :thread-api/api-build-insert-block-tree
                                                                       (state/get-current-repo) args)
          {:keys [error]} (when-not dry-run
                            (ui-outliner-tx/transact!
                             {:outliner-op :insert-blocks}
                             (doseq [{:keys [title] page-uuid :uuid} pages]
                               (outliner-op/create-page! title {:uuid page-uuid :split-namespace? true
                                                               :require-planned-uuid? true}))
                             (doseq [{:keys [blocks target-id opts]} inserts]
                               (outliner-op/insert-blocks! blocks target-id opts))))]
    (when error (throw (ex-info error {})))
    (when-not dry-run (ui-handler/re-render-root!))
    (clj->js {:blocks tree :dry-run (boolean dry-run)})))

(defn move-blocks
  "Moves blocks, with their children, to a position relative to a target block
  or page, in one transaction."
  [args* options*]
  (p/let [args (js->clj args* :keywordize-keys true)
          {:keys [dry-run]} (js->clj options* :keywordize-keys true)
          {:keys [block-ids target-id opts]} (state/<invoke-db-worker :thread-api/api-build-move-blocks
                                                                      (state/get-current-repo) args)
          {:keys [error]} (when-not dry-run
                            (ui-outliner-tx/transact!
                             {:outliner-op :move-blocks}
                             (outliner-op/move-blocks! block-ids target-id opts)))]
    (when error (throw (ex-info error {})))
    (when-not dry-run (ui-handler/re-render-root!))
    (clj->js {:uuids (mapv str block-ids) :moved (not dry-run)})))

(defn import-edn
  "Given EDN data as a transitized string, converts to EDN and imports it."
  [edn-data*]
  (p/let [edn-data (sqlite-util/read-transit-str edn-data*)
          {:keys [error]} (ui-outliner-tx/transact!
                           {:outliner-op :batch-import-edn}
                           (outliner-op/batch-import-edn! edn-data {}))]
    (when error (throw (ex-info error {})))
    (ui-handler/re-render-root!)))

(defn export-edn
  "Given sqlite.export options, exports the current graph as a json map with the
  :export-body key containing a transit string of the export EDN"
  [options*]
  (p/let [options (-> (js->clj options* :keywordize-keys true)
                      (update :export-type (fnil keyword :graph)))
          result (state/<invoke-db-worker :thread-api/export-edn (state/get-current-repo) options)]
    (when (:export-edn-error result)
      (throw (ex-info (str "Export EDN Error: " (:export-edn-error result)) {})))
    {:export-body (sqlite-util/write-transit-str result)
     :graph (string/replace-first (state/get-current-repo) common-config/db-version-prefix "")}))
