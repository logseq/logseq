(ns frontend.worker.handler.transaction
  "Transaction, outliner operation, and worker-state synchronization operations."
  (:require
   [datascript.core :as d]
   [frontend.common.thread-api :refer [def-thread-api]]
   [frontend.worker-common.util :as worker-util]
   [frontend.worker.db-listener :as db-listener]
   [frontend.worker.handler.block :as block-handler]
   [frontend.worker.plain-value :as worker-plain]
   [frontend.worker.shared-service :as shared-service]
   [frontend.worker.state :as worker-state]
   [frontend.worker.undo-redo :as worker-undo-redo]
   [lambdaisland.glogi :as log]
   [logseq.common.util :as common-util]
   [logseq.common.util.date-time :as date-time-util]
   [logseq.db :as ldb]
   [logseq.db.common.order :as db-order]
   [logseq.outliner.input :as outliner-input]
   [logseq.outliner.recycle :as outliner-recycle]))

(def ^:private recycle-gc-kv :logseq.kv/recycle-last-gc-at)

(goog-define OUTLINER-PERF-LOGGING false)

(def ^:private e2e-perf-op-names
  #{[:insert-blocks]
    [:save-block :insert-blocks]
    [:delete-blocks]})

(defn maybe-run-recycle-gc!
  [conn]
  (let [now (common-util/time-ms)
        last-gc-at (:kv/value (d/entity @conn recycle-gc-kv))]
    (when (or (not (number? last-gc-at))
              (> (- now last-gc-at) outliner-recycle/gc-interval-ms))
      ;; GC runs while the graph opens: a GC write the db refuses must not keep
      ;; the graph from opening
      (try
        (outliner-recycle/gc! conn {:now-ms now})
        (catch :default e
          (log/error ::recycle-gc-failed {:error e})))
      (ldb/transact! conn [{:db/ident recycle-gc-kv
                            :kv/value now}]
                     {:persist-op? false
                      :skip-validate-db? true}))))

(def-thread-api :thread-api/set-context
  [context]
  (when context (worker-state/update-context! context))
  nil)

(def-thread-api :thread-api/transact
  [repo tx-data tx-meta context]
  (assert (some? repo))
  (worker-state/set-db-latest-tx-time! repo)
  (let [conn (worker-state/get-datascript-conn repo)]
    (assert (some? conn) {:repo repo})
    (try
      (let [tx-data' (if (contains? #{:insert-blocks} (:outliner-op tx-meta))
                       (map (fn [tx]
                              (if (and (map? tx) (nil? (:block/order tx)))
                                (assoc tx :block/order (db-order/gen-key nil))
                                tx)) tx-data)
                       tx-data)
            _ (when context (worker-state/set-context! context))
            tx-meta' (dissoc tx-meta :insert-blocks?)]
        (when-not (and (:create-today-journal? tx-meta)
                       (:today-journal-name tx-meta)
                       (seq tx-data')
                       (ldb/get-page @conn (:today-journal-name tx-meta)))
          (worker-util/profile "Worker db transact"
                               (ldb/transact! conn tx-data' tx-meta')))
        (maybe-run-recycle-gc! conn)
        nil)
      (catch :default error
        (log/error ::worker-transact-failed {:tx-meta tx-meta
                                             :tx-count (count tx-data)
                                             :error error})
        (throw error)))))

(defn- perf-time-ms []
  (if (and (exists? js/performance)
           (.-now js/performance))
    (.now js/performance)
    (js/Date.now)))

(defn- log-outliner-op-perf!
  [data]
  (when (:perf-id data)
    (cond
      goog.DEBUG
      (log/info :db-worker/outliner-op-perf
                (assoc data :worker-apply-ms (:apply-ms data)))

      (and OUTLINER-PERF-LOGGING
           (contains? e2e-perf-op-names (:op-names data)))
      (log/info :db-worker/outliner-op-perf
                (select-keys (assoc data :worker-apply-ms (:apply-ms data))
                             [:op-names :worker-apply-ms])))))

(def-thread-api :thread-api/apply-outliner-ops
  [repo ops opts]
  (let [conn (or (worker-state/get-datascript-conn repo)
                 (throw (ex-info "Missing worker graph connection"
                                 {:type :db/missing-connection
                                  :repo repo})))]
    (try
      ;; Folded into this call so the client pays one worker roundtrip
      ;; per outliner op instead of two; must run before apply-ops! so undo
      ;; records pre-op editor state.
      (worker-undo-redo/set-pending-editor-info! repo (:pending-editor-info opts))
      (let [started-at (perf-time-ms)
            perf-id (:ui/perf-id opts)
            editor-row-uuids (:editor-row-uuids opts)
            created-block-uuids (:cli/created-block-uuids opts)
            stress-uuids (:stress/create-tree-uuids opts)
            operation-opts (dissoc opts
                                   :affected-block-uuids
                                   :editor-row-uuids
                                   :cli/created-block-uuids
                                   :pending-editor-info
                                   :return-updated-blocks?
                                   :stress/create-tree-uuids)
            apply-started-at (perf-time-ms)
            operation-result (worker-util/profile
                              "apply outliner ops"
                              (outliner-input/apply-ops!
                               conn ops (assoc operation-opts :logseq.outliner.input/parse-options
                                               {:repo repo
                                                :user-config (get-in @worker-state/*state [:config repo])
                                                :date-formatter (or (:logseq.property.journal/title-format
                                                                     (d/entity @conn :logseq.class/Journal))
                                                                    date-time-util/default-journal-title-formatter)})))
            applied-at (perf-time-ms)
            db-after @conn
            stress-snapshot (when stress-uuids
                              {:stress/returned-result (some? operation-result)
                               :stress/present (worker-plain/stress-uuid-presence db-after stress-uuids)
                               :stress/at-ms (js/Date.now)})
            delta (db-listener/take-outliner-op-delta! perf-id)
            listener-perf (db-listener/take-outliner-op-perf! perf-id)
            listener-at (perf-time-ms)
            editor-rows (when (seq editor-row-uuids)
                          (select-keys
                           (:blocks (block-handler/canonical-blocks
                                     @conn editor-row-uuids))
                           editor-row-uuids))
            response (cond-> {:result (worker-plain/worker-plain-value
                                       db-after operation-result)}
                       (seq created-block-uuids)
                       (assoc :cli/created-block-ids
                              (mapv #(d/entid db-after [:block/uuid %]) created-block-uuids))
                       stress-snapshot (assoc :stress/create-tree-apply stress-snapshot)
                       delta (assoc :delta delta)
                       (seq editor-row-uuids)
                       (assoc :editor-row-uuids editor-row-uuids
                              :editor-rows editor-rows))
            plain-at (perf-time-ms)
            perf-data {:apply-ms (- applied-at apply-started-at)
                       :listener-ms (- listener-at applied-at)
                       :plain-ms (- plain-at listener-at)
                       :total-ms (- plain-at started-at)
                       :listener listener-perf}
            response-with-perf (cond-> response
                                 goog.DEBUG (assoc :perf perf-data))]
        (log-outliner-op-perf!
         (merge (dissoc perf-data :listener)
                {:perf-id perf-id
                 :op-names (mapv first ops)
                 :op-count (count ops)}))
        response-with-perf)
      (catch :default error
        (let [data (ex-data error)
              {:keys [type payload]} (when (map? data) data)]
          (case type
            :notification
            (do
              (log/error ::apply-outliner-ops-failed error)
              (shared-service/broadcast-to-clients! :notification [(:message payload) (:type payload) (:clear? payload) (:uid payload) (:timeout payload)
                                                                   (select-keys payload [:i18n-key :i18n-args])])
              (throw error))
            (throw error)))))))

(def-thread-api :thread-api/sync-app-state
  [new-state]
  (when (and (contains? new-state :git/current-repo)
             (nil? (:git/current-repo new-state)))
    (log/error :thread-api/sync-app-state {:reason :nil-current-repo}))
  (worker-state/set-new-state! new-state)
  nil)
