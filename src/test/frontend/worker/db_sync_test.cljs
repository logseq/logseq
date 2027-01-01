(ns frontend.worker.db-sync-test
  (:require
   [cljs.test :refer [async deftest is testing use-fixtures]]
   [clojure.set :as set]
   [clojure.string :as string]
   [datascript.conn :as dc]
   [datascript.core :as d]
   [datascript.storage :as ds-storage]
   [frontend.common.crypt :as crypt]
   [frontend.test.noise :as test-noise]
   [frontend.worker.db-core :as db-core]
   [frontend.worker.db-listener :as db-listener]
   [frontend.worker.db.migrate :as db-migrate]
   [frontend.worker-common.util :as worker-util]
   [frontend.worker.handler.page :as worker-page]
   [frontend.worker.pipeline :as worker-pipeline]
   [frontend.worker.platform :as platform]
   [frontend.worker.shared-service :as shared-service]
   [frontend.worker.state :as worker-state]
   [frontend.worker.sync :as db-sync]
   [frontend.worker.sync.apply-txs :as sync-apply]
   [frontend.worker.sync.assets :as sync-assets]
   [frontend.worker.sync.auth :as sync-auth]
   [frontend.worker.sync.client-op :as client-op]
   [frontend.worker.sync.crypt :as sync-crypt]
   [frontend.worker.sync.handle-message :as sync-handle-message]
   [frontend.worker.sync.large-title :as sync-large-title]
   [frontend.worker.sync.log-and-state :as sync-log-state]
   [frontend.worker.sync.presence :as sync-presence]
   [frontend.worker.sync.temp-sqlite :as sync-temp-sqlite]
   [frontend.worker.sync.transport :as sync-transport]
   [frontend.worker.sync.upload :as sync-upload]
   [frontend.worker.sync.util :as sync-util]
   [frontend.worker.undo-redo :as undo-redo]
   [logseq.common.config :as common-config]
   [logseq.common.util :as common-util]
   [logseq.common.util.date-time :as date-time-util]
   [logseq.common.util.page-ref :as page-ref]
   [logseq.db :as ldb]
   [logseq.db-sync.checksum :as sync-checksum]
   [logseq.db-sync.node.storage :as sync-node-storage]
   [logseq.db-sync.order :as sync-order]
   [logseq.db-sync.storage :as sync-storage]
   [logseq.db-sync.tx-sanitize :as tx-sanitize]
   [logseq.db-sync.worker.handler.sync :as sync-handler]
   [logseq.db-sync.worker.ws :as ws]
   [logseq.db.common.delete-blocks :as delete-blocks]
   [logseq.db.common.sqlite :as common-sqlite]
   [logseq.db.common.normalize :as db-normalize]
   [logseq.db.frontend.schema :as db-schema]
   [logseq.db.frontend.validate :as db-validate]
   [logseq.db.sqlite.export :as sqlite-export]
   [logseq.db.sqlite.util :as sqlite-util]
   [logseq.db.test.helper :as db-test]
   [logseq.graph-parser.block :as gp-block]
   [logseq.outliner.core :as outliner-core]
   [logseq.outliner.input :as outliner-input]
   [logseq.outliner.op :as outliner-op]
   [logseq.outliner.page :as outliner-page]
   [logseq.outliner.property :as outliner-property]
   [logseq.outliner.recycle :as outliner-recycle]
   [promesa.core :as p]))

(def ^:private test-repo "test-db-sync-repo")
(def ^:private local-tx-meta
  {:client-id "test-client"
   :local-tx? true})

(defn- test-sync-client
  []
  {:repo test-repo
   :graph-id "graph-1"})

(def ^:private recycle-built-in-props
  #{:logseq.property.recycle/original-parent
    :logseq.property.recycle/original-page
    :logseq.property.recycle/original-order})

(defn- with-silenced-console-error
  "Silences expected error logging without swallowing thrown exceptions."
  [f]
  (let [original-console-error (.-error js/console)]
    (aset js/console "error" (fn [& _] nil))
    (try
      (f)
      (finally
        (aset js/console "error" original-console-error)))))

(def ^:private *logseq-db-hooks (atom nil))

(def reset-logseq-db-hooks-fixture
  {:before
   (fn []
     (reset! *logseq-db-hooks
             {:transact-fn @ldb/*transact-fn
              :transact-pipeline-fn @ldb/*transact-pipeline-fn
              :transact-invalid-callback @ldb/*transact-invalid-callback})
     (reset! ldb/*transact-fn nil)
     (reset! ldb/*transact-pipeline-fn nil)
     (reset! ldb/*transact-invalid-callback nil))
   :after
   (fn []
     (let [{:keys [transact-fn transact-pipeline-fn transact-invalid-callback]} @*logseq-db-hooks]
       (reset! ldb/*transact-fn transact-fn)
       (reset! ldb/*transact-pipeline-fn transact-pipeline-fn)
       (reset! ldb/*transact-invalid-callback transact-invalid-callback)
       (reset! *logseq-db-hooks nil)))})

(use-fixtures :once (test-noise/mute-console-fixture ::db-sync-test))
(use-fixtures :each reset-logseq-db-hooks-fixture)

(defn- make-storage-sql
  []
  (let [Database (js/require "better-sqlite3")
        sql (#'sync-node-storage/wrap-db (new Database ":memory:"))]
    (sync-storage/init-schema! sql)
    sql))

(defn- kvs-rows
  [sql]
  (mapv (fn [row]
          [(aget row "addr") (aget row "content") (aget row "addresses")])
        (.exec sql "select addr, content, addresses from kvs order by addr")))

(defn- non-recycle-validation-entities
  [validation]
  (->> (:errors validation)
       (map :entity)
       (remove (fn [entity]
                 (contains? recycle-built-in-props (:db/ident entity))))))

(defn- new-client-ops-db
  []
  (let [Database (js/require "better-sqlite3")
        db (new Database ":memory:")]
    (client-op/ensure-sqlite-schema! db)
    db))

(defn- sqlite-get-row
  [^js db sql & args]
  (let [^js stmt (.prepare db sql)]
    (if (seq args)
      (.apply (.-get stmt) stmt (to-array args))
      (.get stmt))))

(defn- client-op-tx-row
  [db tx-id]
  (sqlite-get-row db
                  (str "select tx_id, pending, failed, created_at "
                       "from client_ops where kind = 'tx' and tx_id = ? limit 1")
                  (str tx-id)))

(defn- client-ops-tx-counts
  [^js db & {:keys [outliner-op]}]
  (let [sql (str "select "
                 "coalesce(sum(case when pending = 1 then 1 else 0 end), 0) as pending, "
                 "coalesce(sum(case when failed = 1 then 1 else 0 end), 0) as failed, "
                 "count(*) as total "
                 "from client_ops where kind = 'tx'"
                 (when outliner-op " and outliner_op = ?"))
        row (if outliner-op
              (sqlite-get-row db sql (name outliner-op))
              (sqlite-get-row db sql))]
    {:pending (aget row "pending")
     :failed (aget row "failed")
     :total (aget row "total")}))

(defn- pending-fix-txs
  [repo]
  (->> (sync-apply/pending-txs repo)
       (filterv #(= :fix (:outliner-op %)))))

(defn- seed-duplicate-sibling-orders!
  [{:keys [conn child1 child2 child3]}]
  (d/transact! conn [[:db/add (:db/id child1) :block/order "b5w"]
                     [:db/add (:db/id child2) :block/order "b5w"]
                     [:db/add (:db/id child3) :block/order "b5xV"]])
  {:child1-id (:db/id child1)
   :child2-id (:db/id child2)
   :child3-id (:db/id child3)})

(defn- enqueue-duplicate-order-fix!
  [conn child1-id child2-id]
  (#'sync-apply/repair-applied-txs!
   conn
   {:tx-data [(d/datom child1-id :block/order "b5w" 1 true)
              (d/datom child2-id :block/order "b5w" 1 true)]}))

(defn- sibling-orders
  [db parent]
  (->> (:block/_parent (d/entity db (:db/id parent)))
       (map :block/order)
       vec))

(defn- reject-inflight-tx!
  [client tx-id & {:keys [error-detail retryable]
                   :or {error-detail "db transact failed"
                        retryable false}}]
  (let [raw-message (js/JSON.stringify
                     (clj->js (cond-> {:type "tx/reject"
                                       :reason "db transact failed"
                                       :t 3
                                       :failed-tx-id (str tx-id)
                                       :retryable retryable}
                                (some? error-detail) (assoc :error-detail error-detail))))]
    (try
      (with-silenced-console-error
        #(sync-handle-message/handle-message! test-repo client raw-message))
      nil
      (catch :default e
        e))))

(defn- sync-conflict-rows
  [db block-uuid]
  (try
    (let [^js db db
          ^js stmt (.prepare db (str "select block_uuid, attr, value "
                                     "from sync_conflicts where block_uuid = ? "
                                     "order by id asc"))]
      (->> (.all stmt (str block-uuid))
           (mapv (fn [row]
                   {:block-uuid (aget row "block_uuid")
                    :attr (aget row "attr")
                    :value (aget row "value")}))))
    (catch :default _
      [])))

(defn- seed-client-op-txs!
  [repo txs]
  (doseq [tx txs]
    (client-op/upsert-local-tx-entry!
     repo
     {:tx-id (:db-sync/tx-id tx)
      :created-at (:db-sync/created-at tx)
      :pending? (if (contains? tx :db-sync/pending?) (:db-sync/pending? tx) true)
      :failed? (if (contains? tx :db-sync/failed?) (:db-sync/failed? tx) false)
      :outliner-op (:db-sync/outliner-op tx)
      :undo-redo (:db-sync/undo-redo? tx)
      :forward-outliner-ops (or (:db-sync/forward-outliner-ops tx) [])
      :inverse-outliner-ops (or (:db-sync/inverse-outliner-ops tx) [])
      :inferred-outliner-ops? (:db-sync/inferred-outliner-ops? tx)
      :normalized-tx-data (or (:db-sync/normalized-tx-data tx) [])
      :reversed-tx-data (or (:db-sync/reversed-tx-data tx) [])})))

(defn- promise-like?
  [result]
  (or (p/promise? result)
      (and (some? result)
           (fn? (.-then result)))))

(def ^:private remote-apply-test-settle-ms 500)

(declare minimal-platform)

(defn- mark-graph-synced!
  "Sets :logseq.kv/graph-remote?, as upload and download do: undo and redo
  then replay the semantic ops, not the datoms of the change, and each local
  transaction is kept as a client-op row."
  [conn]
  (d/transact! conn [(ldb/kv :logseq.kv/graph-remote? true)] {:persist-op? false}))

(defn- with-datascript-conns*
  "Registers the conns as test-repo's and records local transactions as the
  db listener does. The graph is marked as one that syncs, the only kind that
  keeps the client-op rows these tests read, unless `local-graph?`."
  [db-conn ops-conn {:keys [local-graph?]} f]
  (let [db-prev @worker-state/*datascript-conns
        ops-prev @worker-state/*client-ops-conns]
    (when (and db-conn (not local-graph?))
      (mark-graph-synced! db-conn))
    (swap! client-op/*repo->pending-local-tx-count dissoc test-repo)
    (reset! worker-state/*datascript-conns {test-repo db-conn})
    (reset! worker-state/*client-ops-conns {test-repo ops-conn})
    (undo-redo/clear-history! test-repo)
    ;; Keep sync-message tests deterministic under strict local-tx validation.
    (when (and ops-conn (nil? (client-op/get-local-tx test-repo)))
      (client-op/update-local-tx test-repo 0))
    (when ops-conn
      (d/listen! db-conn ::listen-db
                 (fn [tx-report]
                   (db-sync/enqueue-local-tx! test-repo tx-report))))
    (let [result (f)
          cleanup (fn []
                    (when ops-conn
                      (d/unlisten! db-conn ::listen-db))
                    ;; An async test that calls done before this runs lets
                    ;; the next test start first; the conns and the history
                    ;; are then that test's.
                    (when (identical? db-conn (get @worker-state/*datascript-conns test-repo))
                      (undo-redo/clear-history! test-repo)
                      (swap! client-op/*repo->pending-local-tx-count dissoc test-repo)
                      (reset! worker-state/*datascript-conns db-prev)
                      (reset! worker-state/*client-ops-conns ops-prev)))]
      (if (promise-like? result)
        (.finally (js/Promise.resolve result) cleanup)
        (do
          (cleanup)
          result)))))

(defn- with-datascript-conns
  [db-conn ops-conn f]
  (with-datascript-conns* db-conn ops-conn {} f))

(defn- with-local-graph-conns
  "with-datascript-conns for a graph that does not sync."
  [db-conn ops-conn f]
  (with-datascript-conns* db-conn ops-conn {:local-graph? true} f))

(defn- setup-parent-child
  []
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "page 1"}
                 :blocks [{:block/title "parent"
                           :build/children [{:block/title "child 1"}
                                            {:block/title "child 2"}
                                            {:block/title "child 3"}]}]}]})
        client-ops-conn (new-client-ops-db)
        parent (db-test/find-block-by-content @conn "parent")
        child1 (db-test/find-block-by-content @conn "child 1")
        child2 (db-test/find-block-by-content @conn "child 2")
        child3 (db-test/find-block-by-content @conn "child 3")]
    {:conn conn
     :client-ops-conn client-ops-conn
     :parent parent
     :child1 child1
     :child2 child2
     :child3 child3}))

(defn- mark-graph-remote!
  "Marks the graph of a setup map as one that syncs, as upload and download
  do, and returns the map. The stored checksum is kept only on such a graph."
  [{:keys [conn] :as setup}]
  (d/transact! conn [(ldb/kv :logseq.kv/graph-remote? true)])
  setup)

(defn- setup-two-parents
  []
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "page 1"}
                 :blocks [{:block/title "parent a"
                           :build/children [{:block/title "a child 1"}
                                            {:block/title "a child 2"}]}
                          {:block/title "parent b"
                           :build/children [{:block/title "b child 1"}
                                            {:block/title "b child 2"}]}]}]})
        client-ops-conn (new-client-ops-db)]
    {:conn conn
     :client-ops-conn client-ops-conn
     :parent-a (db-test/find-block-by-content @conn "parent a")
     :parent-b (db-test/find-block-by-content @conn "parent b")
     :a-child-1 (db-test/find-block-by-content @conn "a child 1")
     :b-child-1 (db-test/find-block-by-content @conn "b child 1")}))

(defn- block-id->uuid
  [db block-id]
  (cond
    (uuid? block-id)
    block-id

    (and (vector? block-id) (= :block/uuid (first block-id)))
    (second block-id)

    (number? block-id)
    (or (some-> (d/entity db block-id) :block/uuid)
        block-id)

    :else
    block-id))

(defn- property-id->ident
  [db property-id]
  (cond
    (qualified-keyword? property-id)
    property-id

    (number? property-id)
    (or (some-> (d/entity db property-id) :db/ident)
        property-id)

    :else
    property-id))

(defn- normalize-op-block-ids
  [db [op args :as op-entry]]
  (let [id (fn [v] (block-id->uuid db v))
        property-id (fn [v] (property-id->ident db v))
        ids (fn [vs] (mapv id vs))]
    (case op
      :save-block
      (let [[block opts] args
            block' (cond-> block
                     (and (map? block)
                          (uuid? (:db/id block)))
                     ((fn [m]
                        (cond-> (dissoc m :db/id)
                          (nil? (:block/uuid m))
                          (assoc :block/uuid (:db/id m)))))
                     (and (map? block)
                          (nil? (:block/uuid block))
                          (number? (:db/id block)))
                     (assoc :block/uuid (id (:db/id block))))]
        [op [block' opts]])

      :insert-blocks
      [op [(first args) (id (second args)) (nth args 2)]]

      :apply-template
      [op [(id (first args)) (id (second args)) (nth args 2)]]

      :delete-blocks
      [op [(ids (first args)) (second args)]]

      :move-blocks
      [op [(ids (first args)) (id (second args)) (nth args 2)]]

      :move-blocks-up-down
      [op [(ids (first args)) (second args)]]

      :indent-outdent-blocks
      [op [(ids (first args)) (second args) (nth args 2)]]

      :set-block-property
      [op [(id (first args)) (property-id (second args)) (nth args 2)]]

      :remove-block-property
      [op [(id (first args)) (property-id (second args))]]

      :delete-property-value
      [op [(id (first args)) (property-id (second args)) (nth args 2)]]

      :create-property-text-block
      [op [(some-> (first args) id) (property-id (second args)) (nth args 2) (nth args 3)]]

      :batch-set-property
      [op [(ids (first args)) (property-id (second args)) (nth args 2) (nth args 3)]]

      :batch-remove-property
      [op [(ids (first args)) (property-id (second args))]]

      :batch-delete-property-value
      [op [(ids (first args)) (property-id (second args)) (nth args 2)]]

      :class-add-property
      [op [(id (first args)) (property-id (second args))]]

      :class-remove-property
      [op [(id (first args)) (property-id (second args))]]

      :upsert-property
      [op [(some-> (first args) property-id) (second args) (nth args 2)]]

      :upsert-closed-value
      [op [(property-id (first args)) (second args)]]

      :delete-closed-value
      [op [(property-id (first args)) (id (second args))]]

      :add-existing-values-to-closed-values
      [op [(property-id (first args)) (second args)]]

      op-entry)))

(defn- apply-ops!
  [conn ops opts]
  (outliner-op/apply-ops! conn
                          (mapv #(normalize-op-block-ids @conn %) ops)
                          opts))

(defn- upload-pending-and-assert-converged!
  [conn server-conn]
  (let [{:keys [tx-entries drop-tx-ids]}
        (sync-apply/prepare-upload-tx-entries conn (sync-apply/pending-txs test-repo))]
    (doseq [{:keys [tx-data outliner-op]} tx-entries]
      ;; Validate raw lookups before the server's stale-rebase handling can drop them.
      (d/with @server-conn tx-data)
      (#'sync-handler/apply-tx-entry!
       server-conn {:tx (sqlite-util/write-transit-str tx-data) :outliner-op outliner-op}))
    (is (= (sync-checksum/recompute-checksum @conn)
           (sync-checksum/recompute-checksum @server-conn)))
    (sync-apply/mark-pending-txs-false! test-repo (into drop-tx-ids (map :tx-id tx-entries)))
    (is (empty? (sync-apply/pending-txs test-repo)))))

(defn- mentions-tempid?
  [tempids item]
  (cond
    (map? item) (contains? tempids (:db/id item))
    (vector? item) (boolean (some #(and (string? %) (contains? tempids %)) item))
    :else false))

(deftest outliner-upload-chunks-preserve-entities-and-acknowledgment-test
  (doseq [delete? [false true]]
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          _ (when delete? (outliner-page/delete! conn (:block/uuid parent)))
          server-conn (d/conn-from-db @conn)
          new-block-uuids (vec (repeatedly 6 random-uuid))
          ;; The inserted blocks are created under string tempids equal to
          ;; their uuids, and their datoms refer to one another through them.
          new-block-tempids (set (map str new-block-uuids))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      (if delete?
                        [[:recycle-delete-permanently [(:block/uuid parent)]]]
                        [[:insert-blocks [(mapv (fn [n block-uuid]
                                                  {:block/uuid block-uuid
                                                   :block/title (str "Chunk block " n)})
                                                (range 6)
                                                new-block-uuids)
                                          (:db/id parent) {:sibling? false :keep-uuid? true}]]])
                      local-tx-meta)
          (with-redefs [sync-apply/max-upload-request-datoms (if delete? 2 15)]
            ;; tempid-requests counts the requests that carry any datom of the
            ;; inserted blocks. How many requests the whole upload takes is
            ;; not asserted: the insert also replaces the page's
            ;; :block/updated-at, whose datoms carry no tempid, and their
            ;; position in the tx varies between runs; when they fall outside
            ;; the tempid group they travel in a request of their own.
            (loop [requests 0
                   tempid-requests 0]
              (let [pending (sync-apply/pending-txs test-repo)
                    {:keys [tx-entries]} (sync-apply/prepare-upload-tx-entries test-repo conn pending)]
                (if (seq tx-entries)
                  (do
                    (is (< requests 20) "Chunk progress must be bounded")
                    (when (< requests 20)
                      (is (= tx-entries (:tx-entries (sync-apply/prepare-upload-tx-entries test-repo conn pending)))
                          "Before acknowledgment a retry must contain the same chunk")
                      (doseq [{:keys [tx-data outliner-op]} tx-entries]
                        (d/with @server-conn tx-data)
                        (let [entry {:tx (sqlite-util/write-transit-str tx-data) :outliner-op outliner-op}]
                          (#'sync-handler/apply-tx-entry! server-conn entry)
                          ;; A lost response resends the chunk before advancing the cursor.
                          (#'sync-handler/apply-tx-entry! server-conn entry)))
                      (#'sync-apply/commit-large-upload-progress! test-repo tx-entries)
                      (sync-apply/mark-pending-txs-false! test-repo (keep :tx-id tx-entries))
                      (recur (inc requests)
                             (cond-> tempid-requests
                               (some #(mentions-tempid? new-block-tempids %)
                                     (mapcat :tx-data tx-entries))
                               inc))))
                  (do
                    (if delete?
                      (is (> requests 1) "Permanent deletion must span requests")
                      (is (= 1 tempid-requests) "Interleaved tempid dependencies must stay in one atomic request"))
                    (is (empty? (sync-apply/pending-txs test-repo)))
                    (is (= (sync-checksum/recompute-checksum @conn)
                           (sync-checksum/recompute-checksum @server-conn)))))))))))))

(deftest additional-outliner-operations-upload-test
  (doseq [op [:restore-recycled :recycle-delete-permanently :collapse-expand-blocks :batch-import-edn]
          rebase? [false true]]
    (testing (str op ", rebase=" rebase?)
      (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
            [_ recycled-uuid] (outliner-page/create! conn "Recycled upload page" {})
            _ (outliner-page/delete! conn recycled-uuid)
            source-conn (db-test/create-conn-with-blocks
                         [{:page {:block/title "Imported upload page"}
                           :blocks [{:block/title "Imported child"}]}])
            export-map (sqlite-export/build-export @source-conn
                                                   {:export-type :page
                                                    :page-id (:db/id (ldb/get-page @source-conn "Imported upload page"))})
            args (case op
                   (:restore-recycled :recycle-delete-permanently) [recycled-uuid]
                   :collapse-expand-blocks [[{:block/uuid (:block/uuid child1) :block/collapsed? true}] {}]
                   :batch-import-edn [export-map {}])
            server-conn (d/conn-from-db @conn)]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (let [result (apply-ops! conn [[op args]] local-tx-meta)]
              (is (nil? (:error result))))
            (when rebase?
              (let [remote-tx (:tx-data (ldb/transact! server-conn
                                                     [[:db/add (:db/id child2) :block/title "Remote edit"]]))]
                (sync-apply/apply-remote-tx! test-repo nil remote-tx)))
            (case op
              :restore-recycled (is (not (ldb/recycled? (d/entity @conn [:block/uuid recycled-uuid]))))
              :recycle-delete-permanently (is (nil? (d/entity @conn [:block/uuid recycled-uuid])))
              :collapse-expand-blocks (is (true? (:block/collapsed? (d/entity @conn (:db/id child1)))))
              :batch-import-edn (is (some? (ldb/get-page @conn "Imported upload page"))))
            (upload-pending-and-assert-converged! conn server-conn)))))))

(deftest rebase-save-new-page-reference-and-insert-sibling-test
  (doseq [persisted-bad-history? [false true]
          recycle? [false true]
          move-reference-to-library? [false true]]
    (testing (str "reference plus Enter, persisted bad history=" persisted-bad-history?
                  ", recycle=" recycle? ", move reference to Library=" move-reference-to-library?)
      (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
            [_ recycled-uuid] (outliner-page/create! conn "TickTick" {})
            remote-conn (d/conn-from-db @conn)
            parsed-ref (gp-block/page-name->map "New Contact" @conn true
                                                date-time-util/default-journal-title-formatter)
            page-uuid (:block/uuid parsed-ref)]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (apply-ops! conn
                        [[:save-block [{:block/uuid (:block/uuid child1)
                                        :block/title (str "Call [[" page-uuid "]]")
                                        :block/refs [parsed-ref]} {}]]
                         [:insert-blocks [[{:block/title "" :block/uuid (random-uuid)}]
                                          (:db/id child1) {:sibling? true}]]]
                        (assoc local-tx-meta :outliner-op :insert-blocks))
            (let [inserted (ldb/get-right-sibling (d/entity @conn (:db/id child1)))
                  inserted-uuid (:block/uuid inserted)
                  pending (first (sync-apply/pending-txs test-repo))
                  tx-id (:tx-id pending)]
              (is (not= page-uuid inserted-uuid))
              (when-not persisted-bad-history?
                (is (= inserted-uuid
                       (get-in pending [:forward-outliner-ops 1 1 0 0 :block/uuid]))))
              (when persisted-bad-history?
                ;; The affected client stored the created reference UUID as the
                ;; inserted sibling UUID, while its durable datoms stayed correct.
                (client-op/upsert-local-tx-entry!
                 test-repo
                 (assoc pending
                        :normalized-tx-data (:tx pending)
                        :reversed-tx-data (:reversed-tx pending)
                        :forward-outliner-ops
                        (-> (:forward-outliner-ops pending)
                            (assoc-in [1 1 0 0 :block/uuid] page-uuid)
                            (assoc-in [1 1 0 0 :block/parent] [:block/uuid nil])))))
              (when recycle?
                (apply-ops! conn [[:delete-page [recycled-uuid {}]]] local-tx-meta))
              (when move-reference-to-library?
                (apply-ops! conn
                            [[:move-blocks [[page-uuid]
                                             (:block/uuid (ldb/get-built-in-page @conn common-config/library-page-name))
                                             {:sibling? false}]]]
                            local-tx-meta))
              (dotimes [attempt 2]
                (let [title (str "Remote edit " attempt)
                      remote-tx (:tx-data (ldb/transact! remote-conn
                                                        [[:db/add (:db/id child2) :block/title title]]))]
                  (is (= :applied
                         (try
                           (sync-apply/apply-remote-tx! test-repo nil remote-tx)
                           :applied
                           (catch :default error (ex-message error)))))
                  (is (= title (:block/title (d/entity @conn (:db/id child2)))))
                  (is (= "New Contact" (:block/title (d/entity @conn [:block/uuid page-uuid]))))
                  (is (= (when move-reference-to-library?
                           (:db/id (ldb/get-built-in-page @conn common-config/library-page-name)))
                         (:db/id (:block/parent (d/entity @conn [:block/uuid page-uuid])))))
                  (is (= inserted-uuid
                         (:block/uuid (ldb/get-right-sibling (d/entity @conn (:db/id child1)))))))
                (is (= inserted-uuid
                       (get-in (client-op/get-local-tx-entry test-repo tx-id)
                               [:forward-outliner-ops 1 1 0 0 :block/uuid]))))
              (is (some #{tx-id} (map :tx-id (sync-apply/pending-txs test-repo))))
              (when recycle?
                (is (ldb/recycled? (d/entity @conn [:block/uuid recycled-uuid]))))
              (upload-pending-and-assert-converged! conn remote-conn))))))))

(deftest rebase-persisted-nil-reference-test
  (doseq [scenario [:local-page :same-name-remote-page :missing-metadata]]
    (testing (name scenario)
      (let [recoverable? (not= :missing-metadata scenario)
            remote-page-uuid (when (= :same-name-remote-page scenario) (random-uuid))
            {:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
            server-conn (d/conn-from-db @conn)
            parsed-ref (gp-block/page-name->map "Reference Page" @conn true
                                               date-time-util/default-journal-title-formatter)
            ref-uuid (:block/uuid parsed-ref)
            block-uuid (:block/uuid child1)
            sibling-uuid (random-uuid)
            descendant-uuid (random-uuid)
            title (str "See [[" ref-uuid "]]")
            entity (fn [id] (d/entity @conn [:block/uuid id]))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (apply-ops! conn
                        [[:save-block [{:block/uuid block-uuid
                                        :block/title title
                                        :block/refs [parsed-ref]} {}]]
                         [:insert-blocks [[{:block/title "" :block/uuid sibling-uuid}
                                           {:block/title "Child note"
                                            :block/uuid descendant-uuid
                                            :block/parent [:block/uuid sibling-uuid]}]
                                          (:db/id child1)
                                          {:sibling? true :keep-uuid? true}]]]
                        (assoc local-tx-meta :outliner-op :insert-blocks))
            (let [{:keys [tx-id tx reversed-tx forward-outliner-ops] :as pending}
                  (first (sync-apply/pending-txs test-repo))
                  saved-title (:block/title (entity block-uuid))
                  forward (update-in forward-outliner-ops [0 1 0]
                                     (fn [block]
                                       (cond-> (assoc block :block/refs #{nil})
                                         (= :local-page scenario)
                                         (dissoc :block.temp/sync-created-refs)

                                         (not recoverable?)
                                         (dissoc :block.temp/sync-rebase-refs
                                                 :block.temp/sync-created-refs))))]
              (is (= :save-block (ffirst forward)))
              (is (string/starts-with? saved-title "See "))
              (is (= sibling-uuid (-> (entity descendant-uuid) :block/parent :block/uuid)))
              (client-op/upsert-local-tx-entry!
               test-repo (assoc pending :normalized-tx-data tx
                                :reversed-tx-data reversed-tx :forward-outliner-ops forward))
              (let [page-tx (when remote-page-uuid
                              (:tx-data (outliner-page/create @server-conn "Reference Page"
                                                              {:uuid remote-page-uuid})))
                    remote-tx (into [[:db/add (:db/id child2) :block/title "Remote edit"]] page-tx)]
                (sync-apply/apply-remote-tx! test-repo nil
                                            (:tx-data (ldb/transact! server-conn remote-tx))))
              (is (= "Remote edit" (:block/title (entity (:block/uuid child2)))))
              (when recoverable?
                (is (= (str "See [[" (or remote-page-uuid ref-uuid) "]]")
                       (:block/raw-title (entity block-uuid))))
                (sync-apply/apply-remote-tx!
                 test-repo nil
                 (:tx-data (ldb/transact! server-conn
                                          [[:db/add (:db/id child2) :block/title "Second remote edit"]])))
                (is (= "Second remote edit" (:block/title (entity (:block/uuid child2))))))
              (let [row (client-op-tx-row client-ops-conn tx-id)]
                (if recoverable?
                  (do
                    (is (= 1 (aget row "pending")))
                    (is (= 0 (aget row "failed")))
                    (is (= saved-title (:block/title (entity block-uuid))))
                    (is (= #{(or remote-page-uuid ref-uuid)}
                           (set (map :block/uuid (:block/refs (entity block-uuid))))))
                    (is (= sibling-uuid (-> (entity descendant-uuid) :block/parent :block/uuid)))
                    (is (= "Child note" (:block/title (entity descendant-uuid))))
                    (upload-pending-and-assert-converged! conn server-conn))
                  (do
                    (is (= 0 (aget row "pending")))
                    (is (= 1 (aget row "failed")))
                    (is (= "child 1" (:block/title (entity block-uuid))))
                    (is (nil? (entity descendant-uuid)))
                    (is (= 1 (:failed-local (db-sync/status test-repo))))
                    (client-op/cleanup-finished-history-ops! test-repo #{})
                    (is (= forward (:forward-outliner-ops
                                    (client-op/get-local-tx-entry test-repo tx-id))))))))))))))

(deftest rebase-insert-page-in-library-with-reference-test
  (doseq [with-reference? [false true]]
    (testing (str "Library page insertion, with reference=" with-reference?)
      (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
            server-conn (d/conn-from-db @conn)
            library (ldb/get-built-in-page @conn common-config/library-page-name)
            parsed-ref (gp-block/page-name->map "Referenced Page" @conn true
                                                date-time-util/default-journal-title-formatter)
            title (if with-reference?
                    (str "Page with [[" (:block/uuid parsed-ref) "]]")
                    "Library Page")
            page (cond-> (gp-block/page-name->map title @conn true
                                                 date-time-util/default-journal-title-formatter)
                   with-reference? (assoc :block/refs [parsed-ref]))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (apply-ops! conn [[:insert-blocks [[page] (:db/id library)
                                              {:sibling? false :keep-uuid? true}]]]
                        local-tx-meta)
            (let [page-uuid (:block/uuid page)
                  page-before (d/entity @conn [:block/uuid page-uuid])
                  pending (first (sync-apply/pending-txs test-repo))]
              (is (= page-uuid (get-in pending [:forward-outliner-ops 0 1 0 0 :block/uuid])))
              (ldb/transact! server-conn [[:db/add (:db/id child1) :block/title "Remote edit"]])
              (sync-apply/apply-remote-tx! test-repo nil
                                         [[:db/add (:db/id child1) :block/title "Remote edit"]])
              (let [inserted (d/entity @conn [:block/uuid page-uuid])]
                (is (ldb/page? inserted))
                (is (= (:block/title page-before) (:block/title inserted)))
                (is (= (:block/uuid library) (:block/uuid (:block/parent inserted))))
                (is (= "Remote edit" (:block/title (d/entity @conn (:db/id child1)))))
                (when with-reference?
                  (is (= (set (map :block/uuid (:block/refs page-before)))
                         (set (map :block/uuid (:block/refs inserted)))))
                  (is (contains? (set (map :block/uuid (:block/refs inserted))) (:block/uuid parsed-ref)))
                  (is (= "Referenced Page"
                         (:block/title (d/entity @conn [:block/uuid (:block/uuid parsed-ref)]))))))
              (upload-pending-and-assert-converged! conn server-conn))))))))

(deftest rebase-multiple-insertions-preserves-identities-test
  (doseq [keep-uuid? [false true]
          replace-empty-target? [false true]]
    (let [{:keys [conn client-ops-conn child1 child2 child3]} (setup-parent-child)
          _ (when replace-empty-target?
              (ldb/transact! conn [[:db/add (:db/id child1) :block/title ""]]))
          server-conn (d/conn-from-db @conn)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:insert-blocks [[{:block/uuid (random-uuid) :block/title "First insertion"}]
                                       (:db/id child1) {:sibling? true :keep-uuid? keep-uuid?
                                                        :replace-empty-target? replace-empty-target?}]]
                       [:insert-blocks [[{:block/uuid (random-uuid) :block/title "Second insertion"}]
                                       (:db/id child2) {:sibling? true :keep-uuid? keep-uuid?}]]]
                      local-tx-meta)
          (let [first-uuid (if replace-empty-target?
                             (:block/uuid child1)
                             (:block/uuid (ldb/get-right-sibling (d/entity @conn (:db/id child1)))))
                second-uuid (:block/uuid (ldb/get-right-sibling (d/entity @conn (:db/id child2))))]
            (apply-ops! conn [[:save-block [{:block/uuid second-uuid :block/title "Second edited"} {}]]]
                        local-tx-meta)
            (let [remote-tx (:tx-data (ldb/transact! server-conn
                                                   [[:db/add (:db/id child3) :block/title "Remote edit"]]))]
              (is (= :applied (try (sync-apply/apply-remote-tx! test-repo nil remote-tx)
                                  :applied (catch :default e (ex-message e))))))
            (is (= "First insertion" (:block/title (d/entity @conn [:block/uuid first-uuid]))))
            (is (= "Second edited" (:block/title (d/entity @conn [:block/uuid second-uuid]))))
            (doseq [{:keys [tx-data outliner-op]} (:tx-entries (sync-apply/prepare-upload-tx-entries
                                                             conn (sync-apply/pending-txs test-repo)))]
              (is (true? (#'sync-handler/apply-tx-entry!
                          server-conn {:tx (sqlite-util/write-transit-str tx-data) :outliner-op outliner-op}))))
            (is (= (sync-checksum/recompute-checksum @conn)
                   (sync-checksum/recompute-checksum @server-conn)))))))))

(deftest compound-save-empty-target-then-insert-preserves-identities-test
  (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
        _ (ldb/transact! conn [[:db/add (:db/id child1) :block/title ""]])
        server-conn (d/conn-from-db @conn)
        first-uuid (random-uuid)
        second-uuid (random-uuid)]
    (with-datascript-conns conn client-ops-conn
      (fn []
        (apply-ops! conn
                    [[:save-block [{:block/uuid (:block/uuid child1) :block/title "Typed"} {}]]
                     [:insert-blocks [[{:block/uuid first-uuid :block/title "First"}
                                       {:block/uuid second-uuid :block/title "Second"}]
                                      (:db/id child1) {:sibling? true :keep-uuid? true
                                                       :replace-empty-target? false}]]]
                    local-tx-meta)
        (let [tx (:tx-data (ldb/transact! server-conn [[:db/add (:db/id child2) :block/title "Remote"]]))]
          (sync-apply/apply-remote-tx! test-repo nil tx))
        (doseq [[id title] [[(:block/uuid child1) "Typed"] [first-uuid "First"] [second-uuid "Second"]]]
          (is (= title (:block/title (d/entity @conn [:block/uuid id])))))
        (upload-pending-and-assert-converged! conn server-conn)))))

(deftest rebase-nested-insert-then-delete-preserves-tree-test
  (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
        server-conn (d/conn-from-db @conn)
        root-uuid (random-uuid)
        child-uuid (random-uuid)
        grandchild-uuid (random-uuid)]
    (with-datascript-conns conn client-ops-conn
      (fn []
        (apply-ops! conn
                    [[:insert-blocks [[{:block/uuid root-uuid :block/title "Inserted root"}
                                      {:block/uuid child-uuid :block/title "Inserted child"
                                       :block/parent [:block/uuid root-uuid]}
                                      {:block/uuid grandchild-uuid :block/title "Inserted grandchild"
                                       :block/parent [:block/uuid child-uuid]}]
                                     (:db/id child1) {:sibling? true :keep-uuid? true}]]]
                    local-tx-meta)
        (is (= child-uuid (:block/uuid (:block/parent (d/entity @conn [:block/uuid grandchild-uuid])))))
        (apply-ops! conn [[:delete-blocks [[child-uuid] {}]]
                         [:recycle-delete-permanently [child-uuid]]] local-tx-meta)
        (is (nil? (d/entity @conn [:block/uuid grandchild-uuid])))
        (let [remote-tx (:tx-data (ldb/transact! server-conn
                                               [[:db/add (:db/id child2) :block/title "Remote edit"]]))]
          (is (= :applied (try (sync-apply/apply-remote-tx! test-repo nil remote-tx)
                              :applied (catch :default e (ex-message e))))))
        (is (= "Inserted root" (:block/title (d/entity @conn [:block/uuid root-uuid]))))
        (is (nil? (d/entity @conn [:block/uuid child-uuid])))
        (is (nil? (d/entity @conn [:block/uuid grandchild-uuid])))
        (doseq [{:keys [tx-data outliner-op]} (:tx-entries (sync-apply/prepare-upload-tx-entries
                                                         conn (sync-apply/pending-txs test-repo)))]
          (is (true? (#'sync-handler/apply-tx-entry!
                      server-conn {:tx (sqlite-util/write-transit-str tx-data) :outliner-op outliner-op}))))
        (is (= (sync-checksum/recompute-checksum @conn)
               (sync-checksum/recompute-checksum @server-conn)))))))

(deftest bookkeeping-timestamps-do-not-revalidate-entities-test
  (testing "an entity that is already invalid on the server must not fail txs
            that only stamp it with :block/updated-at/:block/created-at"
    (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
          ;; the graph is marked synced before the server copy, as a synced
          ;; graph's server has the mark too (with-datascript-conns would
          ;; add it to the local side only)
          _ (mark-graph-synced! conn)
          server-conn (d/conn-from-db @conn)
          new-uuid (random-uuid)
          server-page (db-test/find-page-by-title @server-conn "page 1")]
      ;; Corrupt the shared page on the server: strip a required attr
      ;; bypassing validation (simulating drift accumulated by old versions).
      (d/transact! server-conn [[:db/retract (:db/id server-page) :block/title]])
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:insert-blocks [[{:block/uuid new-uuid :block/title "rapid insert"}]
                                        (:db/id child1)
                                        {:sibling? true :keep-uuid? true}]]
                       [:delete-blocks [[(:block/uuid child2)] {}]]]
                      local-tx-meta)
          (let [prepared (sync-apply/prepare-upload-tx-entries
                          conn (sync-apply/pending-txs test-repo))]
            (is (seq (:tx-entries prepared)))
            (doseq [{:keys [tx-data outliner-op]} (:tx-entries prepared)]
              (is (true? (try (#'sync-handler/apply-tx-entry!
                               server-conn {:tx (sqlite-util/write-transit-str tx-data)
                                            :outliner-op outliner-op})
                              (catch :default e (ex-message e))))))
            ;; the page itself stays divergent (server missing :block/title),
            ;; everything else converges
            (let [local-datoms (set (d/datoms @conn :eavt))
                  server-datoms (set (d/datoms @server-conn :eavt))]
              (is (= #{} (set/difference server-datoms local-datoms)))
              (is (= #{[(:db/id server-page) :block/title "page 1"]}
                     (set (map (juxt :e :a :v)
                               (set/difference local-datoms server-datoms))))))))))))

(deftest stamps-on-missing-entities-are-dropped-test
  (testing "sanitize-tx drops raw-eid stamp ops on entities the server doesn't
            have, so they can't resurrect invalid ghost entities"
    (let [{:keys [conn child1]} (setup-parent-child)
          live-eid (:db/id child1)
          dead-eid (inc (apply max (map :e (d/datoms @conn :eavt))))
          missing-uuid (random-uuid)]
      (is (= [[:db/add live-eid :block/updated-at 1]
              [:db/add [:block/uuid (:block/uuid child1)] :block/title "x"]
              [:db/add [:block/uuid missing-uuid] :block/updated-at 1]
              {:db/id live-eid :block/updated-at 1}
              {:db/id dead-eid :block/title "kept — not a pure stamp"}]
             (#'tx-sanitize/sanitize-tx
              @conn
              [[:db/add dead-eid :block/updated-at 1]
               [:db/add live-eid :block/updated-at 1]
               [:db/add [:block/uuid (:block/uuid child1)] :block/title "x"]
               ;; lookup-refs pass through unresolved; the tx fails on them later
               [:db/add [:block/uuid missing-uuid] :block/updated-at 1]
               {:db/id dead-eid :block/updated-at 1}
               {:db/id live-eid :block/updated-at 1}
               {:db/id dead-eid :block/updated-at 1 :block/order "a0"}
               {:db/id dead-eid :block/title "kept — not a pure stamp"}]))))))

(deftest resolve-ws-token-refreshes-when-token-expired-test
  (async done
         (let [fetch-calls (atom [])
               main-thread-calls (atom 0)
               main-thread-prev @worker-state/*main-thread
               worker-state-prev @worker-state/*state
               sync-config-prev @worker-state/*db-sync-config
               fetch-prev js/fetch]
           (reset! worker-state/*db-sync-config {:feature-flags {:worker-auth-refresh? true}})
           (reset! worker-state/*state (assoc worker-state-prev
                                              :auth/id-token "expired-token"
                                              :auth/refresh-token "refresh-token"
                                              :auth/oauth-token-url "https://auth.example.com/oauth2/token"
                                              :auth/oauth-client-id "worker-client-id"))
           (reset! worker-state/*main-thread
                   (fn [qkw & _args]
                     (when (= qkw :thread-api/ensure-id&access-token)
                       (swap! main-thread-calls inc))
                     (p/resolved {:id-token "legacy-token"})))
           (set! js/fetch
                 (fn [url opts]
                   (swap! fetch-calls conj {:url url :opts opts})
                   (let [resp (js-obj)]
                     (aset resp "ok" true)
                     (aset resp "status" 200)
                     (aset resp "text"
                           (fn []
                             (p/resolved "{\"id_token\":\"fresh-worker-token\",\"access_token\":\"fresh-worker-access-token\"}")))
                     (p/resolved resp))))
           (with-redefs [sync-util/auth-token (fn [] "expired-token")
                         sync-auth/id-token-expired? (fn [_token] true)]
             (-> (#'db-sync/<resolve-ws-token)
                 (p/then (fn [token]
                           (is (= 1 (count @fetch-calls)))
                           (is (= 0 @main-thread-calls))
                           (is (= "fresh-worker-token" token))
                           (is (= "fresh-worker-token" (worker-state/get-id-token)))
                           (is (= "fresh-worker-access-token"
                                  (:auth/access-token @worker-state/*state)))))
                 (p/catch (fn [error]
                            (is nil (str error))))
                 (p/finally (fn []
                              (set! js/fetch fetch-prev)
                              (reset! worker-state/*main-thread main-thread-prev)
                              (reset! worker-state/*state worker-state-prev)
                              (reset! worker-state/*db-sync-config sync-config-prev)
                              (done))))))))

(deftest resolve-ws-token-does-not-fallback-to-main-thread-when-feature-flag-disabled-test
  (async done
         (let [fetch-calls (atom 0)
               main-thread-calls (atom 0)
               main-thread-prev @worker-state/*main-thread
               worker-state-prev @worker-state/*state
               sync-config-prev @worker-state/*db-sync-config
               fetch-prev js/fetch]
           (reset! worker-state/*db-sync-config {:feature-flags {:worker-auth-refresh? false}})
           (reset! worker-state/*state (assoc worker-state-prev
                                              :auth/id-token "expired-token"
                                              :auth/refresh-token "refresh-token"
                                              :auth/oauth-token-url "https://auth.example.com/oauth2/token"
                                              :auth/oauth-client-id "worker-client-id"))
           (reset! worker-state/*main-thread
                   (fn [qkw & _args]
                     (when (= qkw :thread-api/ensure-id&access-token)
                       (swap! main-thread-calls inc))
                     (p/resolved {:id-token "fresh-legacy-token"})))
           (set! js/fetch
                 (fn [_url _opts]
                   (swap! fetch-calls inc)
                   (let [resp (js-obj)]
                     (aset resp "ok" true)
                     (aset resp "status" 200)
                     (aset resp "text"
                           (fn []
                             (p/resolved "{\"id_token\":\"fresh-worker-token-2\",\"access_token\":\"fresh-worker-access-token-2\"}")))
                     (p/resolved resp))))
           (with-redefs [sync-util/auth-token (fn [] "expired-token")
                         sync-auth/id-token-expired? (fn [_token] true)]
             (-> (#'db-sync/<resolve-ws-token)
                 (p/then (fn [token]
                           (is (= 1 @fetch-calls))
                           (is (= 0 @main-thread-calls))
                           (is (= "fresh-worker-token-2" token))
                           (is (= "fresh-worker-token-2" (worker-state/get-id-token)))))
                 (p/catch (fn [error]
                            (is nil (str error))))
                 (p/finally (fn []
                              (set! js/fetch fetch-prev)
                              (reset! worker-state/*main-thread main-thread-prev)
                              (reset! worker-state/*state worker-state-prev)
                              (reset! worker-state/*db-sync-config sync-config-prev)
                              (done))))))))

(deftest update-online-users-dedupes-identical-messages-test
  (let [client {:repo test-repo
                :online-users (atom [])
                :ws-state (atom :open)}
        broadcasts (atom [])]
    (with-redefs [shared-service/broadcast-to-clients! (fn [topic payload]
                                                         (swap! broadcasts conj {:topic topic :payload payload}))
                  db-sync/status (constantly {})]
      (#'db-sync/update-online-users! client [{:user-id "u1" :username "Alice"}])
      (#'db-sync/update-online-users! client [{:user-id "u1" :username "Alice"}])
      (is (= 1 (count @broadcasts)))
      (is (= [{:user/uuid "u1" :user/name "Alice"}]
             (get-in (first @broadcasts) [:payload :online-users]))))))

(deftest presence-message-ignores-source-client-test
  (let [client {:repo test-repo
                :online-users (atom [{:user/uuid "u1" :user/name "Alice"}
                                     {:user/uuid "u2" :user/name "Bob"}])
                :ws-state (atom :open)}
        broadcasts (atom [])
        raw-message (js/JSON.stringify
                     (clj->js {:type "presence"
                               :user-id "u1"
                               :editing-block-uuid "block-self"}))]
    (with-redefs [worker-state/get-id-token (fn [] "token")
                  worker-util/parse-jwt (fn [_] {:sub "u1"})
                  client-op/get-local-tx (fn [_repo] 0)
                  shared-service/broadcast-to-clients! (fn [topic payload]
                                                         (swap! broadcasts conj {:topic topic :payload payload}))]
      (sync-handle-message/handle-message! test-repo client raw-message)
      (is (= [{:user/uuid "u1" :user/name "Alice"}
              {:user/uuid "u2" :user/name "Bob"}]
             @(:online-users client)))
      (is (empty? @broadcasts)))))

(deftest presence-message-updates-other-user-test
  (let [client {:repo test-repo
                :online-users (atom [{:user/uuid "u1" :user/name "Alice"}
                                     {:user/uuid "u2" :user/name "Bob"}])
                :ws-state (atom :open)}
        broadcasts (atom [])
        raw-message (js/JSON.stringify
                     (clj->js {:type "presence"
                               :user-id "u2"
                               :editing-block-uuid "block-2"}))]
    (with-redefs [worker-state/get-id-token (fn [] "token")
                  worker-util/parse-jwt (fn [_] {:sub "u1"})
                  client-op/get-local-tx (fn [_repo] 0)
                  shared-service/broadcast-to-clients! (fn [topic payload]
                                                         (swap! broadcasts conj {:topic topic :payload payload}))]
      (sync-handle-message/handle-message! test-repo client raw-message)
      (is (= [{:user/uuid "u1" :user/name "Alice"}
              {:user/uuid "u2" :user/name "Bob" :user/editing-block-uuid "block-2"}]
             @(:online-users client)))
      (is (= 1 (count @broadcasts))))))

(deftest ws-send-tx-batch-serializes-tx-id-as-uuid-string-test
  (let [sent-raw (atom nil)
        ws (doto (js-obj)
             (aset "readyState" 1)
             (aset "send" (fn [raw]
                            (reset! sent-raw raw))))
        tx-id (str (random-uuid))]
    (sync-transport/send! sync-transport/coerce-ws-client-message
                          ws
                          {:type "tx/batch"
                           :t-before 99
                           :txs [{:tx "[]"
                                  :tx-id tx-id
                                  :outliner-op :move-blocks}]})
    (let [payload (js->clj (js/JSON.parse @sent-raw) :keywordize-keys true)
          payload-tx-id (get-in payload [:txs 0 :tx-id])]
      (is (= "tx/batch" (:type payload)))
      (is (= tx-id payload-tx-id))
      (is (string? payload-tx-id)))))

(deftest coerce-ws-server-message-accepts-legacy-tx-reject-shape-test
  (testing "legacy tx/reject with error-detail and UUID-object ids should coerce"
    (let [failed-tx-id (random-uuid)
          success-tx-id (random-uuid)
          coerced (sync-transport/coerce-ws-server-message
                   {:type "tx/reject"
                    :reason "db transact failed"
                    :t 1392
                    :error-detail "legacy server detail"
                    :failed-tx-id {:uuid (str failed-tx-id)}
                    :success-tx-ids [{:uuid (str success-tx-id)}]})]
      (is (= "tx/reject" (:type coerced)))
      (is (= "legacy server detail" (:error-detail coerced)))
      (is (= failed-tx-id (:failed-tx-id coerced)))
      (is (= [success-tx-id] (:success-tx-ids coerced))))))

(deftest flush-pending-honors-stop-upload-debug-flag-test
  (testing "when stop-upload debug flag is enabled, flush-pending should skip preparing/sending tx batches"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          tx-id (random-uuid)
          prepare-calls (atom 0)
          send-calls (atom 0)
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :ws (doto (js-obj)
                        (aset "readyState" 1)
                        (aset "send" (fn [_raw] (swap! send-calls inc))))}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! sync-apply/*repo->latest-remote-tx {test-repo 0})
          (client-op/update-local-tx test-repo 0)
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at 1
             :db-sync/outliner-op :save-block
             :db-sync/normalized-tx-data
             [[:db/add [:block/uuid (:block/uuid child1)]
               :block/title
               "pending upload debug gate test"]]}])
          (with-redefs [worker-state/online? (constantly true)
                        sync-apply/prepare-upload-tx-entries
                        (fn [& _args]
                          (swap! prepare-calls inc)
                          {:tx-entries []
                           :drop-tx-ids []})]
            (#'sync-apply/set-upload-stopped! test-repo true)
            (#'sync-apply/flush-pending! test-repo client)
            (is (= 0 @prepare-calls))
            (is (= 0 @send-calls))

            (#'sync-apply/set-upload-stopped! test-repo false)
            (#'sync-apply/flush-pending! test-repo client)
            (is (= 1 @prepare-calls))
            (is (= 0 @send-calls)))
          (#'sync-apply/set-upload-stopped! test-repo false))))))

(deftest flush-pending-splits-large-upload-request-test
  (async done
         (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
               tx-id (random-uuid)
               split-tempid "large-upload-request-split"
               tx-data (vec (concat
                             (repeat 4999 [:db/add [:block/uuid (:block/uuid child1)]
                                           :block/title
                                           "large upload request split"])
                             [[:db/add split-tempid :block/uuid (random-uuid)]
                              [:db/add split-tempid :block/title "grouped split tail"]]))
               sent (atom [])
               client {:repo test-repo
                       :graph-id "graph-1"
                       :inflight (atom [])
                       :upload-request (atom nil)
                       :ws (doto (js-obj)
                             (aset "readyState" 1)
                             (aset "send" (fn [raw]
                                            (swap! sent conj
                                                   (js->clj (js/JSON.parse raw)
                                                            :keywordize-keys true)))))}]
           (-> (with-datascript-conns
                 conn
                 client-ops-conn
                 (fn []
                   (-> (p/with-redefs [worker-state/online? (constantly true)
                                        sync-crypt/graph-e2ee? (constantly false)]
                         (reset! sync-apply/*repo->latest-remote-tx {test-repo 0})
                         (client-op/update-local-tx test-repo 0)
                         (seed-client-op-txs!
                          test-repo
                          [{:db-sync/tx-id tx-id
                            :db-sync/pending? true
                            :db-sync/created-at 1
                            :db-sync/outliner-op :insert-blocks
                            :db-sync/normalized-tx-data tx-data}])
                         (p/let [_ (#'sync-apply/flush-pending! test-repo client)
                                 _ (let [payload (first @sent)
                                         tx-entry (first (:txs payload))
                                         uploaded-tx (sqlite-util/read-transit-str (:tx tx-entry))]
                                     (is (= "tx/batch" (:type payload)))
                                     (is (nil? (:tx-id tx-entry)))
                                     (is (= 4999 (count uploaded-tx)))
                                     (is (= [] @(:inflight client)))
                                     (sync-apply/ack-upload-response! test-repo client)
                                     (reset! sync-apply/*repo->latest-remote-tx {test-repo 1})
                                     (client-op/update-local-tx test-repo 1)
                                     (#'sync-apply/flush-pending! test-repo client))]
                           (let [payload (second @sent)
                                 tx-entry (first (:txs payload))
                                 uploaded-tx (sqlite-util/read-transit-str (:tx tx-entry))]
                             (is (= "tx/batch" (:type payload)))
                             (is (= (str tx-id) (:tx-id tx-entry)))
                             (is (= 2 (count uploaded-tx)))
                             (is (= [tx-id] @(:inflight client))))))
                       (p/catch (fn [error]
                                  (is nil (str error)))))))
               (p/finally done)))))

(deftest flush-pending-retries-large-upload-chunk-until-server-ack-test
  (async done
         (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
               tx-id (random-uuid)
               tx-data (vec (concat
                             (repeat 5000 [:db/add [:block/uuid (:block/uuid child1)]
                                           :block/title
                                           "large upload retry split"])
                             [[:db/add [:block/uuid (:block/uuid child1)]
                               :block/title
                               "large upload retry tail"]]))
               sent (atom [])
               client {:repo test-repo
                       :graph-id "graph-1"
                       :inflight (atom [])
                       :upload-request (atom nil)
                       :ws (doto (js-obj)
                             (aset "readyState" 1)
                             (aset "send" (fn [raw]
                                            (swap! sent conj
                                                   (js->clj (js/JSON.parse raw)
                                                            :keywordize-keys true)))))}]
           (-> (with-datascript-conns
                 conn
                 client-ops-conn
                 (fn []
                   (-> (p/with-redefs [worker-state/online? (constantly true)
                                        sync-crypt/graph-e2ee? (constantly false)]
                         (reset! sync-apply/*repo->latest-remote-tx {test-repo 0})
                         (client-op/update-local-tx test-repo 0)
                         (seed-client-op-txs!
                          test-repo
                          [{:db-sync/tx-id tx-id
                            :db-sync/pending? true
                            :db-sync/created-at 1
                            :db-sync/outliner-op :insert-blocks
                            :db-sync/normalized-tx-data tx-data}])
                         (p/let [_ (#'sync-apply/flush-pending! test-repo client)
                                 _ (#'sync-apply/flush-pending! test-repo client)]
                           (is (= 2 (count @sent)))
                           (doseq [payload @sent]
                             (let [tx-entry (first (:txs payload))
                                   uploaded-tx (sqlite-util/read-transit-str (:tx tx-entry))]
                               (is (= "tx/batch" (:type payload)))
                               (is (nil? (:tx-id tx-entry)))
                               (is (= 5000 (count uploaded-tx)))))))
                       (p/catch (fn [error]
                                  (is nil (str error)))))))
               (p/finally done)))))

(deftest flush-pending-splits-large-upload-request-with-dependent-blocks-test
  (async done
         (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
               tx-id (random-uuid)
               parent-uuid (random-uuid)
               child-uuid (random-uuid)
               parent-tempid "large-upload-parent"
               child-tempid "large-upload-child"
               parent-tx [[:db/add parent-tempid :block/uuid parent-uuid]
                          [:db/add parent-tempid :block/title "split parent"]
                          [:db/add parent-tempid :block/page [:block/uuid (:block/uuid child1)]]
                          [:db/add parent-tempid :block/parent [:block/uuid (:block/uuid child1)]]
                          [:db/add parent-tempid :block/order "a0"]
                          [:db/add parent-tempid :block/created-at 1]
                          [:db/add parent-tempid :block/updated-at 1]]
               child-tx [[:db/add child-tempid :block/uuid child-uuid]
                         [:db/add child-tempid :block/title "split child"]
                         [:db/add child-tempid :block/page [:block/uuid (:block/uuid child1)]]
                         [:db/add child-tempid :block/parent [:block/uuid parent-uuid]]
                         [:db/add child-tempid :block/order "a1"]
                         [:db/add child-tempid :block/created-at 2]
                         [:db/add child-tempid :block/updated-at 2]]
               tx-data (vec (concat
                             (repeat 4993 [:db/add [:block/uuid (:block/uuid child1)]
                                           :block/title
                                           "large upload dependency split"])
                             parent-tx
                             child-tx))
               sent (atom [])
               client {:repo test-repo
                       :graph-id "graph-1"
                       :inflight (atom [])
                       :upload-request (atom nil)
                       :ws (doto (js-obj)
                             (aset "readyState" 1)
                             (aset "send" (fn [raw]
                                            (swap! sent conj
                                                   (js->clj (js/JSON.parse raw)
                                                            :keywordize-keys true)))))}]
           (-> (with-datascript-conns
                 conn
                 client-ops-conn
                 (fn []
                   (-> (p/with-redefs [worker-state/online? (constantly true)
                                        sync-crypt/graph-e2ee? (constantly false)]
                         (reset! sync-apply/*repo->latest-remote-tx {test-repo 0})
                         (client-op/update-local-tx test-repo 0)
                         (seed-client-op-txs!
                          test-repo
                          [{:db-sync/tx-id tx-id
                            :db-sync/pending? true
                            :db-sync/created-at 1
                            :db-sync/outliner-op :insert-blocks
                            :db-sync/normalized-tx-data tx-data}])
                         (p/let [_ (#'sync-apply/flush-pending! test-repo client)
                                 first-uploaded-tx (let [payload (first @sent)
                                                         tx-entry (first (:txs payload))]
                                                     (is (= "tx/batch" (:type payload)))
                                                     (is (nil? (:tx-id tx-entry)))
                                                     (sqlite-util/read-transit-str (:tx tx-entry)))
                                 _ (do
                                     (is (= 5000 (count first-uploaded-tx)))
                                     (is (= parent-tx (subvec first-uploaded-tx 4993 5000)))
                                     (sync-apply/ack-upload-response! test-repo client)
                                     (reset! sync-apply/*repo->latest-remote-tx {test-repo 1})
                                     (client-op/update-local-tx test-repo 1)
                                     (#'sync-apply/flush-pending! test-repo client))]
                           (let [payload (second @sent)
                                 tx-entry (first (:txs payload))
                                 second-uploaded-tx (sqlite-util/read-transit-str (:tx tx-entry))]
                             (is (= "tx/batch" (:type payload)))
                             (is (= (str tx-id) (:tx-id tx-entry)))
                             (is (= child-tx second-uploaded-tx))
                             (is (= tx-data (vec (concat first-uploaded-tx second-uploaded-tx))))
                             (is (= [tx-id] @(:inflight client))))))
                       (p/catch (fn [error]
                                  (is nil (str error)))))))
               (p/finally done)))))

(deftest flush-pending-does-not-overgroup-existing-lookup-refs-test
  (async done
         (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
               tx-id (random-uuid)
               tx-data (vec (repeat 5001 [:db/add [:block/uuid (:block/uuid child1)]
                                           :block/title
                                           "large upload existing lookup split"]))
               sent (atom [])
               client {:repo test-repo
                       :graph-id "graph-1"
                       :inflight (atom [])
                       :upload-request (atom nil)
                       :ws (doto (js-obj)
                             (aset "readyState" 1)
                             (aset "send" (fn [raw]
                                            (swap! sent conj
                                                   (js->clj (js/JSON.parse raw)
                                                            :keywordize-keys true)))))}]
           (-> (with-datascript-conns
                 conn
                 client-ops-conn
                 (fn []
                   (-> (p/with-redefs [worker-state/online? (constantly true)
                                        sync-crypt/graph-e2ee? (constantly false)]
                         (reset! sync-apply/*repo->latest-remote-tx {test-repo 0})
                         (client-op/update-local-tx test-repo 0)
                         (seed-client-op-txs!
                          test-repo
                          [{:db-sync/tx-id tx-id
                            :db-sync/pending? true
                            :db-sync/created-at 1
                            :db-sync/outliner-op :save-block
                            :db-sync/normalized-tx-data tx-data}])
                         (p/let [_ (#'sync-apply/flush-pending! test-repo client)
                                 first-uploaded-tx (let [payload (first @sent)
                                                         tx-entry (first (:txs payload))]
                                                     (is (= "tx/batch" (:type payload)))
                                                     (is (nil? (:tx-id tx-entry)))
                                                     (sqlite-util/read-transit-str (:tx tx-entry)))
                                 _ (do
                                     (is (= 5000 (count first-uploaded-tx)))
                                     (sync-apply/ack-upload-response! test-repo client)
                                     (reset! sync-apply/*repo->latest-remote-tx {test-repo 1})
                                     (client-op/update-local-tx test-repo 1)
                                     (#'sync-apply/flush-pending! test-repo client))]
                           (let [payload (second @sent)
                                 tx-entry (first (:txs payload))
                                 second-uploaded-tx (sqlite-util/read-transit-str (:tx tx-entry))]
                             (is (= "tx/batch" (:type payload)))
                             (is (= (str tx-id) (:tx-id tx-entry)))
                             (is (= 1 (count second-uploaded-tx)))
                             (is (= tx-data (vec (concat first-uploaded-tx second-uploaded-tx))))
                             (is (= [tx-id] @(:inflight client))))))
                       (p/catch (fn [error]
                                  (is nil (str error)))))))
               (p/finally done)))))

(deftest flush-pending-splits-large-delete-upload-request-test
  (async done
         (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
               tx-id (random-uuid)
               tx-data (vec (repeat 5001 [:db/retractEntity [:block/uuid (:block/uuid child1)]]))
               sent (atom [])
               client {:repo test-repo
                       :graph-id "graph-1"
                       :inflight (atom [])
                       :upload-request (atom nil)
                       :ws (doto (js-obj)
                             (aset "readyState" 1)
                             (aset "send" (fn [raw]
                                            (swap! sent conj
                                                   (js->clj (js/JSON.parse raw)
                                                            :keywordize-keys true)))))}]
           (-> (with-datascript-conns
                 conn
                 client-ops-conn
                 (fn []
                   (-> (p/with-redefs [worker-state/online? (constantly true)
                                        sync-crypt/graph-e2ee? (constantly false)]
                         (reset! sync-apply/*repo->latest-remote-tx {test-repo 0})
                         (client-op/update-local-tx test-repo 0)
                         (seed-client-op-txs!
                          test-repo
                          [{:db-sync/tx-id tx-id
                            :db-sync/pending? true
                            :db-sync/created-at 1
                            :db-sync/outliner-op :delete-blocks
                            :db-sync/normalized-tx-data tx-data}])
                         (p/let [_ (#'sync-apply/flush-pending! test-repo client)
                                 first-uploaded-tx (let [payload (first @sent)
                                                         tx-entry (first (:txs payload))]
                                                     (is (= "tx/batch" (:type payload)))
                                                     (is (nil? (:tx-id tx-entry)))
                                                     (sqlite-util/read-transit-str (:tx tx-entry)))
                                 _ (do
                                     (is (= 5000 (count first-uploaded-tx)))
                                     (sync-apply/ack-upload-response! test-repo client)
                                     (reset! sync-apply/*repo->latest-remote-tx {test-repo 1})
                                     (client-op/update-local-tx test-repo 1)
                                     (#'sync-apply/flush-pending! test-repo client))]
                           (let [payload (second @sent)
                                 tx-entry (first (:txs payload))
                                 second-uploaded-tx (sqlite-util/read-transit-str (:tx tx-entry))]
                             (is (= "tx/batch" (:type payload)))
                             (is (= (str tx-id) (:tx-id tx-entry)))
                             (is (= 1 (count second-uploaded-tx)))
                             (is (= tx-data (vec (concat first-uploaded-tx second-uploaded-tx))))
                             (is (= [tx-id] @(:inflight client))))))
                       (p/catch (fn [error]
                                  (is nil (str error)))))))
               (p/finally done)))))

(deftest large-upload-chunks-keep-value-replacement-in-one-request-test
  ;; The server validates each request as a whole transaction. A retract of a
  ;; required attribute's old value that arrives without the add of its new
  ;; value leaves the entity invalid, and the server rejects the request.
  (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)
        server-conn (d/conn-from-db @conn)
        page (:block/page parent)
        page-ref [:block/uuid (:block/uuid page)]
        child-ref [:block/uuid (:block/uuid child1)]
        old-updated-at (:block/updated-at page)
        new-updated-at (inc old-updated-at)
        ;; The page's timestamp replacement straddles an unrelated datom, so a
        ;; 1-datom cap would put its retract and its add in different requests.
        tx-data [[:db/retract page-ref :block/updated-at old-updated-at]
                 [:db/add child-ref :block/title "child 1 renamed"]
                 [:db/add page-ref :block/updated-at new-updated-at]]]
    (with-datascript-conns conn client-ops-conn
      (fn []
        (seed-client-op-txs! test-repo
                             [{:db-sync/tx-id (random-uuid)
                               :db-sync/pending? true
                               :db-sync/created-at 1
                               :db-sync/outliner-op :save-block
                               :db-sync/normalized-tx-data tx-data}])
        (with-redefs [sync-apply/max-upload-request-datoms 1]
          (loop [requests 0]
            (let [pending (sync-apply/pending-txs test-repo)
                  {:keys [tx-entries]} (sync-apply/prepare-upload-tx-entries test-repo conn pending)]
              (if (and (seq tx-entries) (< requests 10))
                (do
                  (doseq [{:keys [tx-data outliner-op]} tx-entries]
                    (try
                      (#'sync-handler/apply-tx-entry! server-conn
                                                      {:tx (sqlite-util/write-transit-str tx-data)
                                                       :outliner-op outliner-op})
                      (catch :default e
                        (is false (str "The server rejects request " requests ": " (ex-message e))))))
                  (#'sync-apply/commit-large-upload-progress! test-repo tx-entries)
                  (sync-apply/mark-pending-txs-false! test-repo (keep :tx-id tx-entries))
                  (recur (inc requests)))
                (do
                  (is (empty? (sync-apply/pending-txs test-repo)))
                  (is (= new-updated-at
                         (:block/updated-at (d/entity @server-conn (:db/id page)))))
                  (is (= "child 1 renamed"
                         (:block/title (d/entity @server-conn (:db/id child1))))))))))))))

(deftest flush-pending-keeps-oversized-tempid-group-in-one-request-test
  (async done
         (let [{:keys [conn client-ops-conn]} (setup-parent-child)
               tx-id (random-uuid)
               tempid "oversized-tempid-group"
               tx-data (mapv (fn [idx]
                               [:db/add tempid (keyword "large-upload.group" (str "attr-" idx)) idx])
                             (range 5001))
               sent (atom [])
               client {:repo test-repo
                       :graph-id "graph-1"
                       :inflight (atom [])
                       :upload-request (atom nil)
                       :ws (doto (js-obj)
                             (aset "readyState" 1)
                             (aset "send" (fn [raw]
                                            (swap! sent conj
                                                   (js->clj (js/JSON.parse raw)
                                                            :keywordize-keys true)))))}]
           (-> (with-datascript-conns
                 conn
                 client-ops-conn
                 (fn []
                   (-> (p/with-redefs [worker-state/online? (constantly true)
                                        sync-crypt/graph-e2ee? (constantly false)]
                         (reset! sync-apply/*repo->latest-remote-tx {test-repo 0})
                         (client-op/update-local-tx test-repo 0)
                         (seed-client-op-txs!
                          test-repo
                          [{:db-sync/tx-id tx-id
                            :db-sync/pending? true
                            :db-sync/created-at 1
                            :db-sync/outliner-op :insert-blocks
                            :db-sync/normalized-tx-data tx-data}])
                         (p/let [_ (#'sync-apply/flush-pending! test-repo client)]
                           (let [payload (first @sent)
                                 tx-entry (first (:txs payload))
                                 uploaded-tx (sqlite-util/read-transit-str (:tx tx-entry))]
                             (is (= 1 (count @sent)))
                             (is (= "tx/batch" (:type payload)))
                             (is (= (str tx-id) (:tx-id tx-entry)))
                             (is (= 5001 (count uploaded-tx)))
                             (is (= tx-data uploaded-tx))
                             (is (= [tx-id] @(:inflight client))))))
                       (p/catch (fn [error]
                                  (is nil (str error)))))))
               (p/finally done)))))

(deftest flush-pending-reports-upload-response-timeout-test
  (async done
         (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
               tx-id (random-uuid)
               sent (atom [])
               events (atom [])
               timeout-callback (atom nil)
               timeout-ms (atom nil)
               original-set-timeout js/setTimeout
               original-clear-timeout js/clearTimeout
               platform-prev (try
                               (platform/current)
                               (catch :default _ nil))
               client {:repo test-repo
                       :graph-id "graph-1"
                       :inflight (atom [])
                       :upload-request (atom nil)
                       :ws (doto (js-obj)
                             (aset "readyState" 1)
                             (aset "send" (fn [raw]
                                            (swap! sent conj
                                                   (js->clj (js/JSON.parse raw)
                                                            :keywordize-keys true)))))}
               test-platform (assoc-in (minimal-platform :browser)
                                       [:broadcast :post-message!]
                                       (fn [type payload]
                                         (swap! events conj [type payload])))]
           (set! js/setTimeout
                 (fn [f ms]
                   (reset! timeout-callback f)
                   (reset! timeout-ms ms)
                   :upload-timeout))
           (set! js/clearTimeout (fn [& _] nil))
           (platform/set-platform! test-platform)
           (with-datascript-conns
             conn
             client-ops-conn
             (fn []
               (-> (p/with-redefs [worker-state/online? (constantly true)
                                    sync-crypt/graph-e2ee? (constantly false)]
                     (reset! sync-apply/*repo->latest-remote-tx {test-repo 0})
                     (client-op/update-local-tx test-repo 0)
                     (seed-client-op-txs!
                      test-repo
                      [{:db-sync/tx-id tx-id
                        :db-sync/pending? true
                        :db-sync/created-at 1
                        :db-sync/outliner-op :save-block
                        :db-sync/normalized-tx-data
                        [[:db/add [:block/uuid (:block/uuid child1)]
                          :block/title
                          "pending upload timeout report"]]}])
                     (p/let [_ (#'sync-apply/flush-pending! test-repo client)]
                       (is (= "tx/batch" (:type (first @sent))))
                       (is (= [tx-id] @(:inflight client)))
                       (is (= (* 2 60 1000) @timeout-ms))
                       (is (fn? @timeout-callback))
                       (@timeout-callback)
                       (is (= 1 (count @events)))
                       (let [[type payload] (first @events)]
                         (is (= :capture-error type))
                         (is (= "db-sync" (get-in payload [:payload :source])))
                         (is (= "upload-tx-batch" (get-in payload [:payload :operation])))
                         (is (= test-repo (get-in payload [:payload :repo])))
                         (is (= "graph-1" (get-in payload [:payload :graph-id])))
                         (is (= 1 (get-in payload [:payload :tx-count])))
                         (is (= "save-block" (get-in payload [:payload :outliner-op])))
                         (is (= (* 2 60 1000) (get-in payload [:payload :timeout-ms])))
                         (is (= [(str tx-id)] (get-in payload [:extra :tx-ids])))
                         (is (= ["save-block"] (get-in payload [:extra :outliner-ops])))
                         (is (= "Sync upload request did not get response"
                                (ex-message (:error payload)))))
                       (reset! events [])
                       (aset (:ws client) "readyState" 3)
                       (#'sync-apply/start-upload-response-timeout!
                        client
                        {:tx-ids [tx-id]
                         :outliner-ops [:save-block]
                         :t-before 0})
                       (@timeout-callback)
                       (is (empty? @events))))
                   (p/catch (fn [error]
                              (is nil (str error))))
                   (p/finally
                     (fn []
                       (sync-apply/mark-pending-txs-false! test-repo [tx-id])
                       (set! js/setTimeout original-set-timeout)
                       (set! js/clearTimeout original-clear-timeout)
                       (if platform-prev
                         (platform/set-platform! platform-prev)
                         (platform/set-platform! (minimal-platform :browser)))
                       (done)))))))))

(deftest start-active-client-flushes-pending-local-txs-test
  (async done
         (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
               repo (str test-repo "-active-client-" (random-uuid))
               tx-id (random-uuid)
               sent (atom [])
               broadcasts (atom 0)
               latest-prev @db-sync/*repo->latest-remote-tx
               get-datascript-conn worker-state/get-datascript-conn
               get-client-ops-conn worker-state/get-client-ops-conn
               client {:repo repo
                       :graph-id "graph-1"
                       :ws (doto (js-obj)
                             (aset "readyState" 1)
                             (aset "send" (fn [raw]
                                            (swap! sent conj
                                                   (js->clj (js/JSON.parse raw)
                                                            :keywordize-keys true)))))
                       :ws-state (atom :open)
                       :inflight (atom [])
                       :send-queue (atom (p/resolved nil))
                       :receive-queue (atom (p/resolved nil))
                       :asset-queue (atom (p/resolved nil))
                       :pending-pull-since (atom nil)
                       :online-users (atom [])
                       :reconnect (atom {:attempt 0 :timer nil})
                       :stale-kill-timer (atom nil)
                       :last-ws-message-ts (atom (common-util/time-ms))
                       :last-sync-error (atom nil)}
               client-atom (atom client)
               config-atom (atom {:ws-url "wss://sync.example.test/sync/%s"})]
           (swap! client-op/*repo->pending-local-tx-count dissoc repo)
           (undo-redo/clear-history! repo)
           (swap! db-sync/*repo->latest-remote-tx assoc repo 0)
           (-> (p/with-redefs [worker-state/*db-sync-client client-atom
                                worker-state/*db-sync-config config-atom
                                worker-state/get-datascript-conn
                                (fn [repo']
                                  (if (= repo repo')
                                    conn
                                    (get-datascript-conn repo')))
                                worker-state/get-client-ops-conn
                                (fn [repo']
                                  (if (= repo repo')
                                    client-ops-conn
                                    (get-client-ops-conn repo')))
                                sync-util/get-graph-id (fn [_repo] "graph-1")
                                sync-crypt/graph-e2ee? (constantly false)
                                worker-state/online? (constantly true)
                                shared-service/broadcast-to-clients! (fn [& _]
                                                                       (swap! broadcasts inc))]
                 (client-op/update-local-tx repo 0)
                 (seed-client-op-txs!
                  repo
                  [{:db-sync/tx-id tx-id
                    :db-sync/pending? true
                    :db-sync/created-at 1
                    :db-sync/outliner-op :save-block
                    :db-sync/normalized-tx-data
                    [[:db/add [:block/uuid (:block/uuid child1)]
                      :block/title
                      "pending active client flush"]]}])
                 (p/let [_ (db-sync/start! repo)
                         _ @(:send-queue client)]
                   (is (= 1 @broadcasts))
                   (is (= 0 (client-op/get-local-tx repo)))
                   (is (= 0 (get @db-sync/*repo->latest-remote-tx repo)))
                   (is (= [tx-id]
                          (mapv :tx-id (#'sync-apply/pending-txs repo))))
                   (is (nil? @(:last-sync-error client)))
                   (is (= "tx/batch" (:type (first @sent))))
                   (is (= [(str tx-id)]
                          (mapv :tx-id (:txs (first @sent)))))
                   (is (= [tx-id] @(:inflight client)))))
               (p/catch (fn [error]
                          (is nil (str error))))
               (p/finally (fn []
                            (undo-redo/clear-history! repo)
                            (swap! client-op/*repo->pending-local-tx-count dissoc repo)
                            (reset! db-sync/*repo->latest-remote-tx latest-prev)
                            (done)))))))

(deftest receive-queue-failure-updates-last-sync-error-test
  (async done
         (let [repo "receive-queue-last-sync-error-test"
               client {:repo repo
                       :graph-id "graph-1"
                       :receive-queue (atom (p/resolved nil))
                       :last-sync-error (atom nil)}
               captured-error (atom nil)
               rejected-error (ex-info "tx-rejected"
                                       {:type :db-sync/tx-rejected
                                        :reason "db transact failed"})
               set-last-sync-error! sync-util/set-last-sync-error!]
           (-> (p/with-redefs [sync-util/set-last-sync-error!
                               (fn [client' error']
                                 (set-last-sync-error! client' error')
                                 (when (identical? client client')
                                   (reset! captured-error @(:last-sync-error client'))))]
                 (#'db-sync/enqueue-receive-message!
                  client
                  (fn []
                    (throw rejected-error))))
               (p/then (fn [_]
                         (let [last-error @captured-error]
                           (is (= :tx-rejected (:code last-error)))
                           (is (= "tx-rejected" (:message last-error)))
                           (is (= :db-sync/tx-rejected
                                  (get-in last-error [:data :type])))
                           (is (= "db transact failed"
                                  (get-in last-error [:data :reason]))))))
               (p/catch (fn [caught-error]
                          (is nil (str caught-error))))
               (p/finally done)))))

(deftest temp-conn-batch-preserves-cardinality-one-schema-test
  (testing "temp conn batch emits replacement retractions for cardinality-one attrs"
    (let [{:keys [conn child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)]
      (ldb/batch-transact-with-temp-conn!
       conn
       {}
       (fn [temp-conn]
         (ldb/transact! temp-conn [[:db/add [:block/uuid child-uuid] :block/order "a-test"]])))
      (let [child-after (d/entity @conn [:block/uuid child-uuid])
            validation (db-validate/validate-local-db! @conn)]
        (is (= "a-test" (:block/order child-after)))
        (is (empty? (:errors validation))
            (str (:errors validation)))))))

(deftest prepare-upload-tx-entries-drops-empty-txs-test
  (testing "empty tx rows should be dropped from upload batch"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          empty-tx-id (random-uuid)
          valid-tx-id (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id empty-tx-id
             :db-sync/pending? true
             :db-sync/created-at 1
             :db-sync/outliner-op :transact
             :db-sync/normalized-tx-data []}
            {:db-sync/tx-id valid-tx-id
             :db-sync/pending? true
             :db-sync/created-at 2
             :db-sync/outliner-op :save-block
             :db-sync/normalized-tx-data
             [[:db/add [:block/uuid (:block/uuid child1)]
               :block/title
               "valid-title"]]}])
          (let [pending (#'sync-apply/pending-txs test-repo)
                {:keys [tx-entries drop-tx-ids drop-txs]}
                (sync-apply/prepare-upload-tx-entries conn pending)]
            (is (= [empty-tx-id] drop-tx-ids))
            (is (= [{:tx-id empty-tx-id
                     :outliner-op :transact
                     :reason :empty-tx-data}]
                   drop-txs))
            (is (= [valid-tx-id] (mapv :tx-id tx-entries)))))))))

(defn- large-block-insert-upload-tx
  [page-uuid parent-uuid block-count]
  (vec
   (mapcat (fn [idx]
             (let [block-uuid (random-uuid)
                   eid (str block-uuid)]
               [[:db/add eid :block/uuid block-uuid idx]
                [:db/add eid :block/title (str "large-client-block-" idx) idx]
                [:db/add eid :block/page [:block/uuid page-uuid] idx]
                [:db/add eid :block/parent [:block/uuid parent-uuid] idx]
                [:db/add eid :block/order "a0" idx]
                [:db/add eid :block/created-at idx idx]
                [:db/add eid :block/updated-at idx idx]]))
           (range block-count))))

(deftest prepare-upload-tx-entries-keeps-large-client-op-test
  (testing "large pending upload ops should stay intact for server-side chunking"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          tx-id (random-uuid)
          page-uuid (:block/uuid (:block/page parent))
          parent-uuid (:block/uuid parent)
          tx-data (large-block-insert-upload-tx page-uuid parent-uuid 120)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at 1
             :db-sync/outliner-op :insert-blocks
             :db-sync/normalized-tx-data tx-data}])
          (let [pending (#'sync-apply/pending-txs test-repo)
                {:keys [tx-entries drop-tx-ids]}
                (sync-apply/prepare-upload-tx-entries conn pending)]
            (is (empty? drop-tx-ids))
            (is (= 1 (count tx-entries)))
            (is (= tx-id (:tx-id (first tx-entries))))
            (is (= tx-data (:tx-data (first tx-entries))))))))))

(deftest sync-counts-counts-only-true-pending-local-ops-test
  (testing "pending-local should count only rows with :db-sync/pending? true"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id (random-uuid)
             :db-sync/created-at 1
             :db-sync/pending? false}
            {:db-sync/tx-id (random-uuid)
             :db-sync/created-at 2
             :db-sync/pending? false}
            {:db-sync/tx-id (random-uuid)
             :db-sync/created-at 3
             :db-sync/pending? true}])
          (let [counts (sync-presence/sync-counts
                        {:get-datascript-conn worker-state/get-datascript-conn
                         :get-client-ops-conn worker-state/get-client-ops-conn
                         :get-pending-local-tx-count client-op/get-pending-local-tx-count
                         :get-unpushed-asset-ops-count client-op/get-unpushed-asset-ops-count
                         :get-local-tx (constantly 0)
                         :get-graph-uuid (constantly nil)
                         :latest-remote-tx {}}
                        test-repo)]
            (is (= 1 (:pending-local counts)))))))))

(deftest sync-counts-reports-stored-local-checksum-test
  (testing "sync status reports stored local checksum without recomputing from client db"
    (doseq [cached-checksum ["stale" nil]]
      (let [counts (sync-presence/sync-counts
                    {:get-datascript-conn (constantly :conn)
                     :get-pending-local-tx-count (constantly 0)
                     :get-unpushed-asset-ops-count (constantly 0)
                     :get-local-tx (constantly 42)
                     :get-local-checksum (constantly cached-checksum)
                     :get-graph-uuid (constantly "graph-1")
                     :latest-remote-tx {test-repo 42}
                     :latest-remote-checksum {test-repo "fresh"}}
                    test-repo)
            payload (sync-presence/rtc-state-payload
                     (constantly counts)
                     {:repo test-repo
                      :ws-state (atom :open)
                      :online-users (atom [])})]
        (is (= cached-checksum (:local-checksum counts)))
        (is (= "graph-1" (:graph-id counts)))
        (is (= "graph-1" (:graph-uuid payload)))))))

(deftest pull-ok-with-older-remote-tx-is-ignored-test
  (testing "pull/ok with remote tx behind local tx does not apply stale tx data"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          parent-id (:db/id parent)
          stale-tx (sqlite-util/write-transit-str [[:db/add parent-id :block/title "stale-title"]])
          raw-message (js/JSON.stringify
                       (clj->js {:type "pull/ok"
                                 :t 4
                                 :checksum "ignored"
                                 :txs [{:t 4 :tx stale-tx}]}))
          latest-prev @db-sync/*repo->latest-remote-tx
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! db-sync/*repo->latest-remote-tx {})
          (try
            (client-op/update-local-tx test-repo 5)
            (sync-handle-message/handle-message! test-repo client raw-message)
            (let [parent' (d/entity @conn parent-id)]
              (is (= "parent" (:block/title parent')))
              (is (= 5 (client-op/get-local-tx test-repo))))
            (finally
              (reset! db-sync/*repo->latest-remote-tx latest-prev))))))))

(deftest pull-ok-out-of-order-stale-response-is-ignored-test
  (testing "late stale pull/ok should not overwrite a newer already-applied tx"
    (async done
           (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
                 parent-id (:db/id parent)
                 new-tx (sqlite-util/write-transit-str [[:db/add parent-id :block/title "remote-new-title"]])
                 stale-tx (sqlite-util/write-transit-str [[:db/add parent-id :block/title "stale-title"]])
                 new-checksum (-> (d/with @conn [[:db/add parent-id :block/title "remote-new-title"]])
                                  :db-after
                                  sync-checksum/recompute-checksum)
                 raw-new (js/JSON.stringify
                          (clj->js {:type "pull/ok"
                                    :t 2
                                    :checksum new-checksum
                                    :txs [{:t 2 :tx new-tx}]}))
                 raw-stale (js/JSON.stringify
                            (clj->js {:type "pull/ok"
                                      :t 1
                                      :checksum "ignored"
                                      :txs [{:t 1 :tx stale-tx}]}))
                 latest-prev @db-sync/*repo->latest-remote-tx
                 client {:repo test-repo
                         :graph-id "graph-1"
                         :inflight (atom [])
                         :online-users (atom [])
                         :ws-state (atom :open)}]
             (reset! db-sync/*repo->latest-remote-tx {})
             (with-datascript-conns conn client-ops-conn
               (fn []
                 (-> (p/let [_ (sync-handle-message/handle-message! test-repo client raw-new)
                             _ (sync-handle-message/handle-message! test-repo client raw-stale)
                             parent' (d/entity @conn parent-id)]
                       (is (= "remote-new-title" (:block/title parent')))
                       (is (= 2 (client-op/get-local-tx test-repo))))
                     (p/finally (fn []
                                 (reset! db-sync/*repo->latest-remote-tx latest-prev)
                                 (done))))))))))

(deftest pull-ok-does-not-anchor-remote-checksum-before-verify-test
  (testing "pull/ok compares the incrementally updated local checksum instead of anchoring the remote checksum"
    (async done
           (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))
                 parent-id (:db/id parent)
                 remote-tx-data [[:db/add parent-id :block/title "remote-checksum-anchor"]]
                 local-checksum-after-remote (-> (d/with @conn remote-tx-data)
                                                 :db-after
                                                 sync-checksum/recompute-checksum)
                 remote-checksum "bad-remote-checksum"
                 raw-message (js/JSON.stringify
                              (clj->js {:type "pull/ok"
                                        :t 1
                                        :checksum remote-checksum
                                        :txs [{:t 1
                                               :tx (sqlite-util/write-transit-str remote-tx-data)}]}))
                 latest-prev @db-sync/*repo->latest-remote-tx
                 client {:repo test-repo
                         :graph-id "graph-1"
                         :inflight (atom [])
                         :online-users (atom [])
                         :ws-state (atom :open)}
                 *captured (atom nil)]
             (with-datascript-conns conn client-ops-conn
               (fn []
                 (reset! db-sync/*repo->latest-remote-tx {})
                 (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
                 (d/listen! conn ::pull-ok-checksum
                            (fn [tx-report]
                              (when (and (seq (:tx-data tx-report))
                                         (not (:batch-tx? @conn)))
                                (db-sync/update-local-sync-checksum! test-repo tx-report))))
                 (p/with-redefs [sync-log-state/rtc-log (fn [type payload]
                                                          (reset! *captured {:type type
                                                                             :payload payload}))]
                   (-> (p/let [_ (sync-handle-message/handle-message! test-repo client raw-message)
                               parent' (d/entity @conn parent-id)]
                         (is (= "remote-checksum-anchor" (:block/title parent')))
                         (is (= 1 (client-op/get-local-tx test-repo)))
                         (is (= local-checksum-after-remote (client-op/get-local-checksum test-repo)))
                         (is (= :rtc.log/checksum-mismatch (:type @*captured)))
                         (is (= local-checksum-after-remote
                                (get-in @*captured [:payload :local-checksum])))
                         (is (= remote-checksum (get-in @*captured [:payload :remote-checksum]))))
                       (p/finally (fn []
                                    (d/unlisten! conn ::pull-ok-checksum)
                                    (reset! db-sync/*repo->latest-remote-tx latest-prev)
                                    (done)))))))))))

(deftest tx-reject-db-transact-failed-surfaces-rejected-tx-test
  (testing "tx/reject with db transact failed includes parsed rejected tx and emits rtc-log"
    (let [rejected-tx {:tx (sqlite-util/write-transit-str [[:db/add [:block/uuid (random-uuid)] :block/title "bad"]])
                       :outliner-op :save-block}
          *captured (atom nil)
          raw-message (js/JSON.stringify
                       (clj->js {:type "tx/reject"
                                 :reason "db transact failed"
                                 :t 3
                                 :data (sqlite-util/write-transit-str rejected-tx)}))
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}]
      (with-redefs [client-op/get-local-tx (constantly 0)
                    sync-handle-message/sync-counts (constantly {})]
        (with-redefs [sync-log-state/rtc-log (fn [type payload]
                                               (reset! *captured {:type type
                                                                  :payload payload}))]
          (try
            (with-silenced-console-error
              #(sync-handle-message/handle-message! test-repo client raw-message))
            (is false "expected tx/reject to fail-fast with rejected tx details")
            (catch :default error
              (let [data (ex-data error)
                    captured @*captured]
                (is (= :db-sync/tx-rejected (:type data)))
                (is (= "db transact failed" (:reason data)))
                (is (= rejected-tx (:data data)))
                (is (= :rtc.log/tx-rejected (:type captured)))
                (is (= :db-sync/tx-rejected (-> captured :payload :type)))
                (is (= rejected-tx (-> captured :payload :data)))))))))))

(deftest tx-reject-db-transact-failed-marks-inflight-op-failed-test
  (testing "non-stale tx/reject should mark inflight ops failed and clear pending state"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          tx-id (random-uuid)
          raw-message (js/JSON.stringify
                       (clj->js {:type "tx/reject"
                                 :reason "db transact failed"
                                 :t 3
                                 :data (sqlite-util/write-transit-str
                                        {:tx (sqlite-util/write-transit-str [[:db/add [:block/uuid (random-uuid)]
                                                                              :block/title
                                                                              "bad"]])
                                         :outliner-op :save-block})}))
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [tx-id])
                  :online-users (atom [])
                  :ws-state (atom :open)}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/created-at 1
             :db-sync/pending? true}])
          (with-redefs [client-op/get-local-tx (constantly 0)]
            (let [error (try
                          (with-silenced-console-error
                            #(sync-handle-message/handle-message! test-repo client raw-message))
                          nil
                          (catch :default e
                            e))
                  ent (client-op-tx-row client-ops-conn tx-id)]
              (is (some? error))
              (is (= :db-sync/tx-rejected
                     (:type (ex-data error))))
              (is (= "db transact failed"
                     (:reason (ex-data error))))
              (is (= [] @(:inflight client)))
              (is (= 0 (aget ent "pending")))
              (is (= 1 (aget ent "failed"))))))))))

(deftest tx-reject-db-transact-failed-rolls-back-rejected-local-delete-test
  (testing "a rejected local tx should not stay applied after it is marked failed"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)
          child-title (:block/title child1)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-core/delete-blocks! conn [child1] {})
          (let [tx-id (:tx-id (first (#'sync-apply/pending-txs test-repo)))
                raw-message (js/JSON.stringify
                             (clj->js {:type "tx/reject"
                                       :reason "db transact failed"
                                       :t 3
                                       :failed-tx-id (str tx-id)}))
                client {:repo test-repo
                        :graph-id "graph-1"
                        :inflight (atom [tx-id])
                        :online-users (atom [])
                        :ws-state (atom :open)}]
            (is (nil? (d/entity @conn [:block/uuid child-uuid])))
            (with-redefs [client-op/get-local-tx (constantly 0)]
              (let [error (try
                            (with-silenced-console-error
                              #(sync-handle-message/handle-message! test-repo client raw-message))
                            nil
                            (catch :default e
                              e))
                    ent (client-op-tx-row client-ops-conn tx-id)
                    child' (d/entity @conn [:block/uuid child-uuid])]
                (is (some? error))
                (is (= :db-sync/tx-rejected
                       (:type (ex-data error))))
                (is (= [] @(:inflight client)))
                (is (= 0 (aget ent "pending")))
                (is (= 1 (aget ent "failed")))
                (is (= child-title (:block/title child')))))))))))

(deftest tx-reject-db-transact-failed-keeps-checksum-aligned-test
  (testing "a rejected local rollback should update the stored checksum incrementally"
    (let [{:keys [conn client-ops-conn child1]} (mark-graph-remote! (setup-parent-child))
          child-uuid (:block/uuid child1)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
          (outliner-core/delete-blocks! conn [child1] {})
          (let [tx-id (:tx-id (first (#'sync-apply/pending-txs test-repo)))
                checksum-after-delete (client-op/get-local-checksum test-repo)
                raw-message (js/JSON.stringify
                             (clj->js {:type "tx/reject"
                                       :reason "db transact failed"
                                       :t 3
                                       :failed-tx-id (str tx-id)}))
                client {:repo test-repo
                        :graph-id "graph-1"
                        :inflight (atom [tx-id])
                        :online-users (atom [])
                        :ws-state (atom :open)}]
            (is (nil? (d/entity @conn [:block/uuid child-uuid])))
            (is (= (sync-checksum/recompute-checksum @conn)
                   checksum-after-delete))
            (with-redefs [client-op/get-local-tx (constantly 0)]
              (let [error (try
                            (with-silenced-console-error
                              #(sync-handle-message/handle-message! test-repo client raw-message))
                            nil
                            (catch :default e
                              e))]
                (is (some? error))
                (is (= :db-sync/tx-rejected
                       (:type (ex-data error))))
                (is (= (sync-checksum/recompute-checksum @conn)
                       (client-op/get-local-checksum test-repo)))))))))))

(deftest tx-reject-db-transact-failed-rolls-back-property-value-delete-test
  (testing "a rejected delete restores generated property value children"
    (let [property-value-uuid (random-uuid)
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/cli-http-prop {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "parent"
                             :build/properties
                             {:user.property/cli-http-prop
                              {:build/property-value :block
                               :block/title "property value"
                               :block/uuid property-value-uuid
                               :build/keep-uuid? true}}}]}]})
          client-ops-conn (new-client-ops-db)
          parent (db-test/find-block-by-content @conn "parent")
          parent-uuid (:block/uuid parent)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
          (outliner-core/delete-blocks! conn [parent] {})
          (let [tx-id (:tx-id (first (#'sync-apply/pending-txs test-repo)))
                raw-message (js/JSON.stringify
                             (clj->js {:type "tx/reject"
                                       :reason "db transact failed"
                                       :t 3
                                       :failed-tx-id (str tx-id)}))
                client {:repo test-repo
                        :graph-id "graph-1"
                        :inflight (atom [tx-id])
                        :online-users (atom [])
                        :ws-state (atom :open)}]
            (is (nil? (d/entity @conn [:block/uuid parent-uuid])))
            (is (nil? (d/entity @conn [:block/uuid property-value-uuid])))
            (with-redefs [client-op/get-local-tx (constantly 0)]
              (let [error (try
                            (with-silenced-console-error
                              #(sync-handle-message/handle-message! test-repo client raw-message))
                            nil
                            (catch :default e
                              e))
                    restored-parent (d/entity @conn [:block/uuid parent-uuid])
                    restored-property-value (d/entity @conn [:block/uuid property-value-uuid])]
                (is (some? error))
                (is (= :db-sync/tx-rejected
                       (:type (ex-data error))))
                (is (some? restored-parent))
                (is (= (:db/id restored-parent)
                       (:db/id (:block/parent restored-property-value))))
                (is (= (sync-checksum/recompute-checksum @conn)
                       (client-op/get-local-checksum test-repo)))))))))))

(deftest tx-reject-db-transact-failed-rebase-keeps-checksum-aligned-test
  (testing "rollback plus rebase of later pending txs should keep the stored checksum aligned"
    (let [{:keys [conn client-ops-conn parent-a a-child-1 b-child-1]} (mark-graph-remote! (setup-two-parents))
          deleted-uuid (:block/uuid a-child-1)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
          (outliner-core/delete-blocks! conn [a-child-1] {})
          (outliner-core/move-blocks! conn [b-child-1] parent-a {:sibling? false})
          (let [pending (#'sync-apply/pending-txs test-repo)
                delete-tx-id (:tx-id (first pending))
                raw-message (js/JSON.stringify
                             (clj->js {:type "tx/reject"
                                       :reason "db transact failed"
                                       :t 3
                                       :failed-tx-id (str delete-tx-id)}))
                client {:repo test-repo
                        :graph-id "graph-1"
                        :inflight (atom (mapv :tx-id pending))
                        :online-users (atom [])
                        :ws-state (atom :open)}]
            (is (nil? (d/entity @conn [:block/uuid deleted-uuid])))
            (is (= (sync-checksum/recompute-checksum @conn)
                   (client-op/get-local-checksum test-repo)))
            (with-redefs [client-op/get-local-tx (constantly 0)]
              (let [error (try
                            (with-silenced-console-error
                              #(sync-handle-message/handle-message! test-repo client raw-message))
                            nil
                            (catch :default e
                              e))]
                (is (some? error))
                (is (= :db-sync/tx-rejected
                       (:type (ex-data error))))
                (is (= (sync-checksum/recompute-checksum @conn)
                       (client-op/get-local-checksum test-repo)))
                (is (= (:block/uuid parent-a)
                       (:block/uuid (:block/parent (d/entity @conn (:db/id b-child-1))))))
                (is (some? (d/entity @conn [:block/uuid deleted-uuid])))))))))))

(deftest tx-reject-db-transact-failed-selectively-updates-inflight-ops-test
  (testing "tx/reject should mark success txs as non-pending and failed tx as failed, leaving later inflight pending"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          success-tx-id (random-uuid)
          failed-tx-id (random-uuid)
          untouched-tx-id (random-uuid)
          raw-message (js/JSON.stringify
                       (clj->js {:type "tx/reject"
                                 :reason "db transact failed"
                                 :t 3
                                 :success-tx-ids [(str success-tx-id)]
                                 :failed-tx-id (str failed-tx-id)}))
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [success-tx-id failed-tx-id untouched-tx-id])
                  :online-users (atom [])
                  :ws-state (atom :open)}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id success-tx-id
             :db-sync/created-at 1
             :db-sync/pending? true}
            {:db-sync/tx-id failed-tx-id
             :db-sync/created-at 2
             :db-sync/pending? true}
            {:db-sync/tx-id untouched-tx-id
             :db-sync/created-at 3
             :db-sync/pending? true}])
          (with-redefs [client-op/get-local-tx (constantly 0)]
            (let [error (try
                          (with-silenced-console-error
                            #(sync-handle-message/handle-message! test-repo client raw-message))
                          nil
                          (catch :default e
                            e))
                  success-ent (client-op-tx-row client-ops-conn success-tx-id)
                  failed-ent (client-op-tx-row client-ops-conn failed-tx-id)
                  untouched-ent (client-op-tx-row client-ops-conn untouched-tx-id)]
              (is (some? error))
              (is (= :db-sync/tx-rejected
                     (:type (ex-data error))))
              (is (= "db transact failed"
                     (:reason (ex-data error))))
              (is (= [] @(:inflight client)))
              (is (= 0 (aget success-ent "pending")))
              (is (not= 1 (aget success-ent "failed")))
              (is (= 0 (aget failed-ent "pending")))
              (is (= 1 (aget failed-ent "failed")))
              (is (= 1 (aget untouched-ent "pending")))
              (is (not= 1 (aget untouched-ent "failed"))))))))))

(deftest tx-reject-missing-blocks-marks-failed-tx-failed-test
  (testing "tx/reject with missing block ids should fail the rejected tx"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          failed-tx-id (random-uuid)
          missing-uuid (:block/uuid parent)
          raw-message (js/JSON.stringify
                       (clj->js {:type "tx/reject"
                                 :reason "db transact failed"
                                 :t 0
                                 :failed-tx-id (str failed-tx-id)
                                 :missing-block-uuids [(str missing-uuid)]}))
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [failed-tx-id])
                  :online-users (atom [])
                  :ws-state (atom :open)}]
      (with-datascript-conns
        conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id failed-tx-id
             :db-sync/created-at 1
             :db-sync/pending? true
             :db-sync/outliner-op :save-block
             :db-sync/normalized-tx-data [[:db/add [:block/uuid missing-uuid] :block/title "local title"]]}])
          (with-redefs [client-op/get-local-tx (constantly 0)]
            (let [error (try
                          (with-silenced-console-error
                            #(sync-handle-message/handle-message! test-repo client raw-message))
                          nil
                          (catch :default e
                            e))
                  failed-ent (client-op-tx-row client-ops-conn failed-tx-id)
                  {:keys [tx-entries]} (#'sync-apply/prepare-upload-tx-entries
                                        conn
                                        (#'sync-apply/pending-txs test-repo))]
              (is (some? error))
              (is (= :db-sync/tx-rejected (:type (ex-data error))))
              (is (= [missing-uuid] (:missing-block-uuids (ex-data error))))
              (is (= [] @(:inflight client)))
              (is (= 0 (aget failed-ent "pending")))
              (is (= 1 (aget failed-ent "failed")))
              (is (empty? tx-entries)))))))))

(deftest tx-reject-retains-retryable-and-error-detail-test
  (testing "tx/reject records server retryable and error-detail on the thrown rejection"
    (let [failed-tx-id (random-uuid)
          raw-message (js/JSON.stringify
                       (clj->js {:type "tx/reject"
                                 :reason "db transact failed"
                                 :t 3
                                 :failed-tx-id (str failed-tx-id)
                                 :retryable false
                                 :error-detail "server exception detail"}))
          *captured (atom nil)
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [failed-tx-id])
                  :online-users (atom [])
                  :ws-state (atom :open)}]
      (with-redefs [client-op/get-local-tx (constantly 0)
                    sync-log-state/rtc-log (fn [type payload]
                                             (reset! *captured {:type type
                                                                :payload payload}))]
        (let [error (try
                      (with-silenced-console-error
                        #(sync-handle-message/handle-message! test-repo client raw-message))
                      nil
                      (catch :default e
                        e))
              data (ex-data error)
              captured @*captured]
          (is (some? error))
          (is (= :db-sync/tx-rejected (:type data)))
          (is (false? (:retryable data)))
          (is (= "server exception detail" (:error-detail data)))
          (is (= :rtc.log/tx-rejected (:type captured)))
          (is (false? (-> captured :payload :retryable)))
          (is (= "server exception detail" (-> captured :payload :error-detail))))))))

(deftest tx-reject-duplicate-order-fix-does-not-regenerate-loop-test
  (testing "a rejected repair rolls back to the server orders without queuing a replacement"
    (let [{:keys [conn client-ops-conn parent] :as setup} (setup-parent-child)
          {:keys [child1-id child2-id]} (seed-duplicate-sibling-orders! setup)
          server-db @conn]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (enqueue-duplicate-order-fix! conn child1-id child2-id)
          (let [fix-txs (pending-fix-txs test-repo)
                fix-tx-id (:tx-id (first fix-txs))
                client {:repo test-repo
                        :graph-id "graph-1"
                        :inflight (atom [fix-tx-id])
                        :online-users (atom [])
                        :ws-state (atom :open)}]
            (is (= 1 (count fix-txs)))
            (is (some? fix-tx-id))
            (is (= 3 (count (distinct (sibling-orders @conn parent)))))
            (with-redefs [client-op/get-local-tx (constantly 3)
                          sync-assets/enqueue-asset-sync! (fn [& _])
                          sync-apply/enqueue-flush-pending! (fn [& _])]
              (let [error (reject-inflight-tx! client fix-tx-id)
                    counts-after (client-ops-tx-counts client-ops-conn :outliner-op :fix)
                    pending-after (pending-fix-txs test-repo)
                    failed-row (client-op-tx-row client-ops-conn fix-tx-id)]
                (is (some? error))
                (is (= :db-sync/tx-rejected (:type (ex-data error))))
                (is (= 0 (aget failed-row "pending")))
                (is (= 1 (aget failed-row "failed")))
                (is (empty? pending-after)
                    "rejected :fix must not be replaced by a new pending :fix")
                (is (= 1 (:failed counts-after)))
                (is (= 0 (:pending counts-after)))
                (is (= (sibling-orders server-db parent) (sibling-orders @conn parent)))
                (sync-handle-message/handle-message! test-repo client
                                                     "{\"type\":\"hello\",\"t\":3}")
                (sync-apply/apply-remote-tx! test-repo client
                                            [[:db/add (:db/id parent) :block/title "remote edit"]])
                (is (= "remote edit" (:block/title (d/entity @conn (:db/id parent)))))
                (is (= (sibling-orders server-db parent) (sibling-orders @conn parent))
                    "an equal-head reconnect and unrelated incoming edit preserve convergence")
                (dotimes [_ 2]
                  (let [next-fix-id (:tx-id (first (pending-fix-txs test-repo)))]
                    (when next-fix-id
                      (reset! (:inflight client) [next-fix-id]))
                    (reject-inflight-tx! client (or next-fix-id fix-tx-id))))
                (let [counts-final (client-ops-tx-counts client-ops-conn :outliner-op :fix)]
                  (is (= 1 (:failed counts-final))
                      "failed :fix rows must not grow on repeated reject")
                  (is (= 0 (:pending counts-final))))))))))))

(deftest tx-reject-duplicate-order-fix-preserves-later-user-edit-test
  (testing "a later user edit and repair of the same block replay in queue order"
    (let [{:keys [conn client-ops-conn parent] :as setup} (setup-parent-child)
          {:keys [child1-id child2-id child3-id]} (seed-duplicate-sibling-orders! setup)
          server-db @conn
          collision-order (:block/order (d/entity server-db child3-id))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (enqueue-duplicate-order-fix! conn child1-id child2-id)
          (let [user-report (d/transact! conn [[:db/add child1-id :block/order collision-order]])
                _ (#'sync-apply/repair-applied-txs! conn user-report)
                [rejected-fix user-tx later-fix :as pending] (sync-apply/pending-txs test-repo)
                fix-tx-id (:tx-id rejected-fix)
                client {:repo test-repo
                        :graph-id "graph-1"
                        :inflight (atom [fix-tx-id])
                        :online-users (atom [])
                        :ws-state (atom :open)}]
            (is (= 3 (count pending)))
            (is (= :fix (:outliner-op rejected-fix) (:outliner-op later-fix)))
            (is (= :db-sync/tx-rejected (:type (ex-data (reject-inflight-tx! client fix-tx-id)))))
            (let [rebased (sync-apply/pending-txs test-repo)
                  replayed-db (reduce (fn [db tx] (d/db-with db (:tx tx))) server-db rebased)]
              (is (= (mapv :tx-id [user-tx later-fix]) (mapv :tx-id rebased)))
              (is (= "b5w" (:block/order (d/entity @conn child2-id))))
              (is (= 3 (count (distinct (sibling-orders @conn parent)))))
              (is (= (sibling-orders replayed-db parent) (sibling-orders @conn parent))))))))))

(deftest tx-reject-stale-keeps-inflight-op-pending-test
  (testing "stale tx/reject should keep inflight ops pending for retry"
    (async done
           (let [{:keys [conn client-ops-conn]} (setup-parent-child)
                 tx-id (random-uuid)
                 *sent (atom [])
                 ws (doto (js-obj)
                      (aset "readyState" 1)
                      (aset "send" (fn [raw]
                                     (swap! *sent conj (js->clj (js/JSON.parse raw) :keywordize-keys true)))))
                 raw-message (js/JSON.stringify
                              (clj->js {:type "tx/reject"
                                        :reason "stale"
                                        :t 3}))
                 client {:repo test-repo
                         :graph-id "graph-1"
                         :ws ws
                         :send-queue (atom (p/resolved nil))
                         :inflight (atom [tx-id])
                         :online-users (atom [])
                         :ws-state (atom :open)}]
             (with-datascript-conns conn client-ops-conn
               (fn []
                 (seed-client-op-txs!
                  test-repo
                  [{:db-sync/tx-id tx-id
                    :db-sync/created-at 1
                    :db-sync/pending? true}])
                 (with-redefs [client-op/get-local-tx (constantly 0)]
                   (sync-handle-message/handle-message! test-repo client raw-message)
                   (-> @(:send-queue client)
                       (p/then (fn [_]
                                 (let [ent (client-op-tx-row client-ops-conn tx-id)]
                                   (is (= [{:type "pull" :since 0}] @*sent))
                                   (is (= [tx-id] @(:inflight client)))
                                   (is (= 1 (aget ent "pending")))
                                   (is (not= 1 (aget ent "failed"))))))
                       (p/finally (fn [] (done)))))))))))

(deftest tx-reject-stale-dedupes-pull-request-test
  (testing "repeated stale tx/reject should not send duplicated pull requests"
    (async done
           (let [*sent (atom [])
                 ws (doto (js-obj)
                      (aset "readyState" 1)
                      (aset "send" (fn [raw]
                                     (swap! *sent conj (js->clj (js/JSON.parse raw) :keywordize-keys true)))))
                 raw-message (js/JSON.stringify
                              (clj->js {:type "tx/reject"
                                        :reason "stale"
                                        :t 3}))
                 client {:repo test-repo
                         :graph-id "graph-1"
                         :ws ws
                         :send-queue (atom (p/resolved nil))
                         :pending-pull-since (atom nil)
                         :inflight (atom [])
                         :online-users (atom [])
                         :ws-state (atom :open)}]
             (with-redefs [client-op/get-local-tx (constantly 0)]
               (sync-handle-message/handle-message! test-repo client raw-message)
               (sync-handle-message/handle-message! test-repo client raw-message)
               (-> @(:send-queue client)
                   (p/then (fn [_]
                             (is (= [{:type "pull" :since 0}] @*sent))
                             (is (= 0 @(:pending-pull-since client)))))
                   (p/finally (fn [] (done)))))))))

(deftest changed-message-dedupes-pull-request-test
  (testing "repeated changed should not send duplicated pull requests"
    (async done
           (let [*sent (atom [])
                 ws (doto (js-obj)
                      (aset "readyState" 1)
                      (aset "send" (fn [raw]
                                     (swap! *sent conj (js->clj (js/JSON.parse raw) :keywordize-keys true)))))
                 raw-message (js/JSON.stringify
                              (clj->js {:type "changed"
                                        :t 10}))
                 client {:repo test-repo
                         :graph-id "graph-1"
                         :ws ws
                         :send-queue (atom (p/resolved nil))
                         :pending-pull-since (atom nil)
                         :inflight (atom [])
                         :online-users (atom [])
                         :ws-state (atom :open)}]
             (with-redefs [client-op/get-local-tx (constantly 3)]
               (sync-handle-message/handle-message! test-repo client raw-message)
               (sync-handle-message/handle-message! test-repo client raw-message)
               (-> @(:send-queue client)
                   (p/then (fn [_]
                             (is (= [{:type "pull" :since 3}] @*sent))
                             (is (= 3 @(:pending-pull-since client)))))
                   (p/finally (fn [] (done)))))))))

(deftest pull-ok-clears-pending-pull-request-marker-test
  (testing "pull/ok clears pending pull marker so future changed can request next pull"
    (let [raw-message (js/JSON.stringify
                       (clj->js {:type "pull/ok"
                                 :t 4
                                 :txs []}))
          client {:repo test-repo
                  :graph-id "graph-1"
                  :ws #js {}
                  :pending-pull-since (atom 3)
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}]
      (with-redefs [client-op/get-local-tx (constantly 3)
                    client-op/update-local-tx (fn [_repo _t] nil)
                    sync-apply/flush-pending! (fn [& _] nil)]
        (sync-handle-message/handle-message! test-repo client raw-message)
        (is (nil? @(:pending-pull-since client)))))))

(deftest hello-checksum-mismatch-logs-warning-test
  (testing "hello with matching t but mismatched checksum logs warning without throwing"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          latest-prev @db-sync/*repo->latest-remote-tx
          raw-message (js/JSON.stringify
                       (clj->js {:type "hello"
                                 :t 0
                                 :checksum "bad-checksum"}))
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! db-sync/*repo->latest-remote-tx {})
          (with-redefs [sync-apply/flush-pending! (fn [& _] nil)
                        sync-assets/enqueue-asset-sync! (fn [& _] nil)]
            (try
              (is (= :ok
                     (try
                       (sync-handle-message/handle-message! test-repo client raw-message)
                       :ok
                       (catch :default _error
                         :thrown))))
              (finally
                (reset! db-sync/*repo->latest-remote-tx latest-prev)))))))))

(deftest hello-checksum-mismatch-logs-warning-for-e2ee-test
  (testing "e2ee graphs also log warning on checksum mismatch without throwing"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          latest-prev @db-sync/*repo->latest-remote-tx
          raw-message (js/JSON.stringify
                       (clj->js {:type "hello"
                                 :t 0
                                 :checksum "bad-checksum"}))
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! db-sync/*repo->latest-remote-tx {})
          (with-redefs [sync-apply/flush-pending! (fn [& _] nil)
                        sync-assets/enqueue-asset-sync! (fn [& _] nil)
                        sync-crypt/graph-e2ee? (constantly true)]
            (try
              (is (= :ok
                     (try
                       (sync-handle-message/handle-message! test-repo client raw-message)
                       :ok
                       (catch :default _error
                         :thrown))))
              (finally
                (reset! db-sync/*repo->latest-remote-tx latest-prev)))))))))

(deftest hello-without-checksum-is-accepted-test
  (testing "legacy hello without checksum is accepted"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          latest-prev @db-sync/*repo->latest-remote-tx
          raw-message (js/JSON.stringify
                       (clj->js {:type "hello"
                                 :t 0}))
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! db-sync/*repo->latest-remote-tx {})
          (with-redefs [sync-apply/flush-pending! (fn [& _] nil)
                        sync-assets/enqueue-asset-sync! (fn [& _] nil)]
            (sync-handle-message/handle-message! test-repo client raw-message)
            (is (= 0 (get @db-sync/*repo->latest-remote-tx test-repo)))
            (reset! db-sync/*repo->latest-remote-tx latest-prev)))))))

(deftest pull-ok-without-checksum-is-accepted-test
  (testing "legacy pull/ok without checksum is accepted"
    (async done
           (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
                 parent-id (:db/id parent)
                 new-tx (sqlite-util/write-transit-str [[:db/add parent-id :block/title "remote-new-title"]])
                 raw-message (js/JSON.stringify
                              (clj->js {:type "pull/ok"
                                        :t 2
                                        :txs [{:t 2 :tx new-tx}]}))
                 latest-prev @db-sync/*repo->latest-remote-tx
                 client {:repo test-repo
                         :graph-id "graph-1"
                         :inflight (atom [])
                         :online-users (atom [])
                         :ws-state (atom :open)}]
             (reset! db-sync/*repo->latest-remote-tx {})
             (with-datascript-conns conn client-ops-conn
               (fn []
                 (-> (p/let [_ (sync-handle-message/handle-message! test-repo client raw-message)
                             parent' (d/entity @conn parent-id)]
                       (is (= "remote-new-title" (:block/title parent')))
                       (is (= 2 (client-op/get-local-tx test-repo))))
                     (p/finally (fn []
                                  (reset! db-sync/*repo->latest-remote-tx latest-prev)
                                  (done))))))))))

(deftest pull-with-migration-publishes-new-journal-block-test
  (async done
    (let [base-conn (db-test/create-conn-with-blocks [{:page {:build/journal 20241216}}])
          receiver-sql (make-storage-sql)
          receiver-storage (sync-storage/new-sqlite-storage receiver-sql)
          conn (d/conn-from-datoms (d/datoms @base-conn :eavt) (d/schema @base-conn)
                                  {:storage receiver-storage})
          journal (ldb/get-journal-page-by-day @conn 20241216)
          journal-ref [:block/uuid (:block/uuid journal)]
          block-uuid (random-uuid)
          title "Written while the receiving client was offline"
          server-sql (make-storage-sql)
          client-ops-conn (new-client-ops-db)
          client (assoc (test-sync-client)
                        :inflight (atom [])
                        :online-users (atom [])
                        :ws-state (atom :open))
          deltas (atom [])
          broadcast-before shared-service/broadcast-to-clients!
          remote-tx-before @db-sync/*repo->latest-remote-tx
          remote-checksum-before @sync-apply/*repo->latest-remote-checksum
          now 1734393600000]
      (-> (p/do!
           (d/conn-from-datoms (d/datoms @conn :eavt) (d/schema @conn)
                               {:storage (sync-storage/new-sqlite-storage server-sql)})
           (let [server-conn (sync-storage/open-conn server-sql)
                 server #js {:sql server-sql :conn server-conn :schema-ready true}
                 entries (mapv (fn [[op tx-data]]
                                 {:tx (sqlite-util/write-transit-str tx-data)
                                  :outliner-op op
                                  :tx-id (str (random-uuid))})
                               [[:db-migrate [[:db/add journal-ref :block/created-at now]]]
                                [:insert-blocks [[:db/add -1 :block/uuid block-uuid]
                                                 [:db/add -1 :block/title title]
                                                 [:db/add -1 :block/parent journal-ref]
                                                 [:db/add -1 :block/page journal-ref]
                                                 [:db/add -1 :block/order "a0"]
                                                 [:db/add -1 :block/created-at now]
                                                 [:db/add -1 :block/updated-at now]]]])
                 response (with-redefs [ws/broadcast! (fn [& _] nil)]
                            (sync-handler/handle-tx-batch! server nil entries 0))
                 pull (sync-handler/pull-response server 0)
                 raw-message (atom nil)]
             (is (= "tx/batch/ok" (:type response)) (:error-detail response))
             (is (= [:db-migrate :insert-blocks] (mapv :outliner-op (:txs pull))))
             (ws/send! #js {:readyState 1 :send #(reset! raw-message %)} pull)
             (is (nil? (d/entity @conn [:block/uuid block-uuid])))
             ;; the receiving client pulls from a server: its graph syncs
             (mark-graph-remote! {:conn conn})
             (swap! db-sync/*repo->latest-remote-tx dissoc test-repo)
             (swap! sync-apply/*repo->latest-remote-checksum dissoc test-repo)
             (reset! ldb/*transact-pipeline-fn worker-pipeline/transact-pipeline)
             (set! shared-service/broadcast-to-clients!
                   (fn [event payload]
                     (when (= :sync-db-changes event)
                       (swap! deltas conj (:delta payload)))))
             (db-listener/listen-db-changes! test-repo conn :handler-keys [:sync-db-to-main-thread])
             (with-datascript-conns conn client-ops-conn
               (fn []
                 (p/let [_ (sync-handle-message/handle-message! test-repo client @raw-message)]
                   (is (= 2 (client-op/get-local-tx test-repo)
                          (get @db-sync/*repo->latest-remote-tx test-repo)))
                   (is (empty? (sync-apply/pending-txs test-repo)))
                   (is (= title (:block/title (d/entity @conn [:block/uuid block-uuid]))
                          (:block/title (d/entity @server-conn [:block/uuid block-uuid]))))
                   (let [delta (first @deltas)
                         block-title (get-in delta [:blocks block-uuid :block/title])
                         journal-upserts (get-in delta [:children (:block/uuid journal) :upsert])
                         reopened (common-sqlite/get-storage-conn receiver-storage db-schema/schema)]
                     (is (= title block-title)
                         "The already-open client must receive the inserted journal block.")
                     (is (some #(= block-uuid (first %)) journal-upserts)
                         "The journal's child list must include the new block.")
                     (is (= title (:block/title (d/entity @reopened [:block/uuid block-uuid]))))))))))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn []
                       (set! shared-service/broadcast-to-clients! broadcast-before)
                       (reset! db-sync/*repo->latest-remote-tx remote-tx-before)
                       (reset! sync-apply/*repo->latest-remote-checksum remote-checksum-before)
                       (.close client-ops-conn)
                       (.close receiver-sql)
                       (.close server-sql)
                       (done)))))))

(deftest pull-ok-batched-txs-preserve-tempid-boundaries-test
  (testing "pull/ok applies tx batches without cross-tx tempid collisions"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          page-uuid (:block/uuid (:block/page parent))
          block-uuid-a (random-uuid)
          block-uuid-b (random-uuid)
          now 1760000000000
          tx-a [[:db/add -1 :block/uuid block-uuid-a]
                [:db/add -1 :block/title "remote-a"]
                [:db/add -1 :block/parent [:block/uuid page-uuid]]
                [:db/add -1 :block/page [:block/uuid page-uuid]]
                [:db/add -1 :block/order 1]
                [:db/add -1 :block/updated-at now]
                [:db/add -1 :block/created-at now]]
          tx-b [[:db/add -1 :block/uuid block-uuid-b]
                [:db/add -1 :block/title "remote-b"]
                [:db/add -1 :block/parent [:block/uuid page-uuid]]
                [:db/add -1 :block/page [:block/uuid page-uuid]]
                [:db/add -1 :block/order 2]
                [:db/add -1 :block/updated-at now]
                [:db/add -1 :block/created-at now]]]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (is (nil? (try
                      (#'sync-apply/apply-remote-txs! test-repo nil [{:tx-data tx-a}
                                                                     {:tx-data tx-b}])
                      nil
                      (catch :default e
                        e)))))))))

(deftest apply-remote-txs-updates-journal-title-format-test
  (testing "remote journal title format changes apply without blocking sync"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:build/journal 20250314}}]})
          client-ops-conn (new-client-ops-db)
          journal (db-test/find-journal-by-journal-day @conn 20250314)
          tx-id-before (:block/tx-id journal)
          journal-class (d/entity @conn :logseq.class/Journal)
          title-format "EEE, dd.MM.yyyy"
          title "Fri, 14.03.2025"
          page-name "fri, 14.03.2025"]
      (reset! ldb/*transact-pipeline-fn worker-pipeline/transact-pipeline)
      (with-datascript-conns conn client-ops-conn
        (fn []
          (#'sync-apply/apply-remote-txs!
           test-repo
           nil
           [{:tx-data [[:db/add (:db/id journal-class)
                        :logseq.property.journal/title-format title-format]
                       [:db/add (:db/id journal) :block/title title]
                       [:db/add (:db/id journal) :block/name page-name]]}])
          (is (= title-format
                 (:logseq.property.journal/title-format
                  (d/entity @conn :logseq.class/Journal))))
          (is (= title
                 (:block/title
                  (db-test/find-journal-by-journal-day @conn 20250314))))
          (is (= page-name
                 (:block/name
                  (db-test/find-journal-by-journal-day @conn 20250314))))
          (is (not= tx-id-before
                    (:block/tx-id
                     (db-test/find-journal-by-journal-day @conn 20250314)))))))))

(deftest apply-remote-txs-applies-db-migration-entry-test
  (testing "pulled db migration txs apply with migration transact semantics"
    (let [conn (db-test/create-conn)
          client-ops-conn (new-client-ops-db)
          block-uuid (random-uuid)
          tx-data [[:db/add -1 :block/uuid block-uuid]
                   [:db/add -1 :block/title "remote-migration-only"]]
          tx-metas (atom [])]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (d/listen! conn ::capture-remote-db-migrate-tx-meta
                     (fn [tx-report]
                       (swap! tx-metas conj (:tx-meta tx-report))))
          (try
            (#'sync-apply/apply-remote-txs! test-repo nil [{:tx-data tx-data
                                                            :outliner-op :db-migrate}])
            (finally
              (d/unlisten! conn ::capture-remote-db-migrate-tx-meta)))
          (is (some (fn [tx-meta]
                      (and (:db-migrate? tx-meta)
                           (:transact-remote? tx-meta)))
                    @tx-metas))
          (is (= "remote-migration-only"
                 (:block/title (first (d/q '[:find [(pull ?e [:block/title]) ...]
                                             :where [?e :block/title "remote-migration-only"]]
                                        @conn))))))))))

(defn- remote-asset-tx-data
  [asset-uuid page-uuid title]
  [[:db/add -1 :block/uuid asset-uuid]
   [:db/add -1 :block/title title]
   [:db/add -1 :block/parent [:block/uuid page-uuid]]
   [:db/add -1 :block/page [:block/uuid page-uuid]]
   [:db/add -1 :block/order "a0"]
   [:db/add -1 :block/created-at 1760000000000]
   [:db/add -1 :block/updated-at 1760000000000]
   [:db/add -1 :block/tags :logseq.class/Asset]
   [:db/add -1 :logseq.property.asset/type "png"]
   [:db/add -1 :logseq.property.asset/size 42]
   [:db/add -1 :logseq.property.asset/checksum "remote-checksum"]
   [:db/add -1 :logseq.property.asset/remote-metadata {:checksum "remote-checksum"
                                                       :type "png"}]])

(defn- minimal-platform
  [owner-source]
  {:env {:runtime (if (= :browser owner-source) :browser :node)
         :owner-source owner-source}
   :storage {}
   :kv {}
   :broadcast {}
   :websocket {}
   :crypto {}
   :timers {}
   :sqlite {}})

(defn- apply-remote-asset-tx-with-owner-source
  [owner-source calls]
  (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
        page-uuid (:block/uuid (:block/page parent))
        asset-uuid (random-uuid)
        title (str "remote-" (name owner-source) "-asset.png")
        client (test-sync-client)]
    (platform/set-platform! (minimal-platform owner-source))
    (with-datascript-conns
      conn
      client-ops-conn
      (fn []
        (p/with-redefs [sync-assets/download-missing-remote-assets!
                        (fn [& _args]
                          (throw (ex-info "incremental sync should not scan all assets" {})))
                        sync-assets/download-remote-assets-if-missing!
                        (fn [repo graph-id candidates]
                          (swap! calls conj [owner-source repo graph-id (mapv :asset-type candidates)])
                          (p/resolved {:total 1
                                       :downloaded 1
                                       :skipped-existing 0}))]
          (p/let [_ (#'sync-apply/apply-remote-txs!
                     test-repo client [{:tx-data (remote-asset-tx-data asset-uuid page-uuid title)}])]
            (is (= title (:block/title (d/entity @conn [:block/uuid asset-uuid]))))))))))

(deftest apply-remote-txs-downloads-missing-assets-for-cli-and-desktop-test
  (async done
         (let [platform-prev (try
                               (platform/current)
                               (catch :default _ nil))
               calls (atom [])]
           (-> (p/let [_ (apply-remote-asset-tx-with-owner-source :cli calls)
                       _ (apply-remote-asset-tx-with-owner-source :electron calls)]
                 (is (some #{[:cli test-repo "graph-1" ["png"]]} @calls))
                 (is (some #{[:electron test-repo "graph-1" ["png"]]} @calls)))
               (p/catch (fn [error]
                          (is false (str "unexpected error: " error))))
               (p/finally
                (fn []
                  (when platform-prev
                    (platform/set-platform! platform-prev))
                  (done)))))))

(deftest journal-asset-download-resumes-without-replaying-the-pull
  (async done
         (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
               page-uuid (:block/uuid (:block/page parent))
               asset-uuid (random-uuid)
               client (assoc (test-sync-client) :asset-queue (atom (p/resolved nil)))
               paused? (atom true)
               downloaded (atom [])
               resume! (fn []
                         (sync-apply/resume-journal-downloads! test-repo client)
                         @(:asset-queue client))]
           (-> (with-datascript-conns
                 conn client-ops-conn
                 (fn []
                   (p/with-redefs [worker-state/*db-sync-client (atom client)
                                   platform/current (constantly (minimal-platform :cli))
                                   sync-auth/asset-paused? (fn [_] @paused?)
                                   platform/asset-stat (constantly (p/resolved nil))
                                   sync-assets/download-remote-asset!
                                   (fn [_ _ id _]
                                     (swap! downloaded conj id)
                                     (p/resolved nil))]
                     (p/let [_ (sync-apply/apply-remote-txs!
                                test-repo client
                                [{:tx-data (remote-asset-tx-data asset-uuid page-uuid "deferred.png")}])
                             _ (client-op/update-local-tx test-repo 42)
                             _ (resume!)
                             _ (is (empty? @downloaded))
                             _ (reset! paused? false)
                             _ (resume!)
                             _ (resume!)]
                       (is (= [asset-uuid] @downloaded))
                       (is (= 42 (client-op/get-local-tx test-repo)))))))
               (p/catch (fn [e] (is false (str e))))
               (p/finally done)))))

(deftest apply-remote-txs-keeps-browser-assets-lazy-test
  (async done
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          page-uuid (:block/uuid (:block/page parent))
          asset-uuid (random-uuid)
          title "remote-browser-asset.png"
          client (test-sync-client)
          calls (atom [])
          platform-prev (try
                          (platform/current)
                          (catch :default _ nil))]
      (platform/set-platform! (minimal-platform :browser))
      (-> (with-datascript-conns
            conn
            client-ops-conn
            (fn []
              (p/with-redefs [sync-assets/download-missing-remote-assets!
                              (fn [& _args]
                                (throw (ex-info "browser sync should not eagerly download assets" {})))
                              sync-assets/download-remote-assets-if-missing!
                              (fn [repo graph-id candidates]
                                (swap! calls conj [repo graph-id candidates])
                                (p/resolved {:total 1
                                             :downloaded 1
                                             :skipped-existing 0}))]
                (p/let [_ (#'sync-apply/apply-remote-txs!
                           test-repo client [{:tx-data (remote-asset-tx-data asset-uuid page-uuid title)}])]
                  (is (= title (:block/title (d/entity @conn [:block/uuid asset-uuid]))))))))
          (p/then (fn [_]
                    (is (= [] @calls))))
          (p/catch (fn [error]
                     (is false (str "unexpected error: " error))))
          (p/finally
            (fn []
              (when platform-prev
                (platform/set-platform! platform-prev))
              (done)))))))

(deftest apply-remote-txs-preserves-many-page-property-values-test
  (testing "remote txs keep both values when a new page-many property is created and then assigned twice"
    (let [graph {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "remote object"}]}]}
          conn-a (db-test/create-conn-with-blocks graph)
          conn-b (d/conn-from-db @conn-a)
          client-ops-conn (new-client-ops-db)
          remote-txs (atom [])
          property-id :plugin.property._test_plugin/x7]
      (d/listen! conn-b ::capture-remote-many-page-property
                 (fn [tx-report]
                   (swap! remote-txs conj
                          {:tx-data (db-normalize/normalize-tx-data
                                     (:db-after tx-report)
                                     (:db-before tx-report)
                                     (:tx-data tx-report))
                           :outliner-op (get-in tx-report [:tx-meta :outliner-op])})))
      (try
        (let [block-id (:db/id (db-test/find-block-by-content @conn-b "remote object"))]
          (outliner-property/upsert-property! conn-b property-id
                                              {:logseq.property/type :page
                                               :db/cardinality :db.cardinality/many}
                                              {:property-name "x7"})
          (outliner-property/set-block-property! conn-b block-id property-id "Page y")
          (outliner-property/set-block-property! conn-b block-id property-id "Page z"))
        (with-datascript-conns conn-a client-ops-conn
          (fn []
            (#'sync-apply/apply-remote-txs! test-repo nil @remote-txs)
            (let [block' (db-test/find-block-by-content @conn-a "remote object")]
              (is (= #{"page y" "page z"}
                     (set (map :block/name (:plugin.property._test_plugin/x7 block'))))))))
        (finally
          (d/unlisten! conn-b ::capture-remote-many-page-property))))))

(deftest batch-transact-preserves-many-page-property-values-test
  (testing "temp conn batch keeps both values when a new page-many property is created and then assigned twice"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "remote object"}]}]})
          block-id (:db/id (db-test/find-block-by-content @conn "remote object"))
          property-id :plugin.property._test_plugin/x7]
      (ldb/batch-transact-with-temp-conn!
       conn
       {}
       (fn [temp-conn]
         (outliner-property/upsert-property! temp-conn property-id
                                             {:logseq.property/type :page
                                              :db/cardinality :db.cardinality/many}
                                             {:property-name "x7"})
         (outliner-property/set-block-property! temp-conn block-id property-id "Page y")
         (outliner-property/set-block-property! temp-conn block-id property-id "Page z")))
      (let [block' (db-test/find-block-by-content @conn "remote object")]
        (is (= #{"page y" "page z"}
               (set (map :block/name (:plugin.property._test_plugin/x7 block')))))))))

(deftest batch-transact-preserves-tag-many-page-property-values-test
  (testing "temp conn batch keeps tag property values when a new many page property is upserted first"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "remote object"}]}]})
          property-id :plugin.property._test_plugin/x7]
      (ldb/batch-transact-with-temp-conn!
       conn
       {}
       (fn [temp-conn]
         (outliner-property/upsert-property! temp-conn property-id
                                             {:logseq.property/type :page
                                              :db/cardinality :db.cardinality/many}
                                             {:property-name "x7"})
         (outliner-page/create! temp-conn "Tag x" {:class? true})
         (let [tag-id (:db/id (ldb/get-page @temp-conn "Tag x"))]
           (outliner-property/set-block-property! temp-conn tag-id property-id "Page y")
           (outliner-property/set-block-property! temp-conn tag-id property-id "Page z"))))
      (let [tag' (ldb/get-page @conn "Tag x")]
        (is (ldb/class? tag'))
        (is (= #{"page y" "page z"}
               (set (map :block/name (:plugin.property._test_plugin/x7 tag')))))))))

(deftest replace-attr-retract-with-retract-entity-preserves-input-order-test
  (testing "temp batch replay transform keeps property schema datoms before later value datoms"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "remote object"}]}]})
          block-id (:db/id (db-test/find-block-by-content @conn "remote object"))
          property-id :plugin.property._test_plugin/x7
          temp-conn (d/conn-from-db @conn)
          *batch-tx-data (volatile! [])]
      (swap! temp-conn assoc
             :skip-store? true
             :batch-tx? true)
      (d/listen! temp-conn ::capture-temp-batch
                 (fn [{:keys [tx-data]}]
                   (vswap! *batch-tx-data into tx-data)))
      (try
        (outliner-property/upsert-property! temp-conn property-id
                                            {:logseq.property/type :page
                                             :db/cardinality :db.cardinality/many}
                                            {:property-name "x7"})
        (outliner-property/set-block-property! temp-conn block-id property-id "Page y")
        (outliner-property/set-block-property! temp-conn block-id property-id "Page z")
        (let [tx-data @*batch-tx-data
              tx-data' (db-normalize/replace-attr-retract-with-retract-entity @temp-conn tx-data)
              schema-index (first (keep-indexed
                                   (fn [idx d]
                                     (when (and (= :db/ident (:a d))
                                                (= property-id (:v d)))
                                       idx))
                                   tx-data'))
              value-index (first (keep-indexed
                                  (fn [idx d]
                                    (when (and (= block-id (:e d))
                                               (= property-id (:a d))
                                               (:added d))
                                      idx))
                                  tx-data'))]
          (is (number? schema-index))
          (is (number? value-index))
          (is (< schema-index value-index)))
        (finally
          (d/unlisten! temp-conn ::capture-temp-batch))))))

(deftest local-checksum-matches-recompute-after-post-pipeline-update-test
  (testing "stored checksum matches recompute when updated from post-pipeline tx report"
    (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [page-id (:db/id (:block/page parent))
                parent-id (:db/id parent)
                block-uuid (random-uuid)
                now 1773661308002
                tx-report* (d/with @conn [[:db/add -1 :block/uuid block-uuid]
                                          [:db/add -1 :block/title "Checksum Block"]
                                          [:db/add -1 :block/parent parent-id]
                                          [:db/add -1 :block/page page-id]
                                          [:db/add -1 :block/order "a0"]
                                          [:db/add -1 :block/created-at now]
                                          [:db/add -1 :block/updated-at now]]
                                   {:outliner-op :insert-blocks})
                tx-report (worker-pipeline/transact-pipeline tx-report*)]
            (db-sync/update-local-sync-checksum! test-repo tx-report)
            (is (= (client-op/get-local-checksum test-repo)
                   (sync-checksum/recompute-checksum (:db-after tx-report))))))))))

(deftest local-checksum-listener-updates-in-release-mode-test
  (testing "db-worker-node release keeps the stored checksum aligned incrementally"
    (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (with-redefs [worker-util/dev-or-test? false]
            (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
            (d/transact! conn [[:db/add (:db/id parent) :block/title "Release checksum block"]])
            (is (= (sync-checksum/recompute-checksum @conn)
                   (client-op/get-local-checksum test-repo)))))))))

(deftest local-checksum-heals-when-covered-commit-lags-test
  (testing "a checksum write lost to process death is recomputed on reopen"
    (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo
                                           (sync-checksum/recompute-checksum @conn)
                                           (:max-tx @conn))
          ;; Commit lands without its checksum write, as when the process dies
          ;; between the graph store and the post-commit checksum update
          (d/transact! conn [[:db/add (:db/id parent) :block/title "lost checksum write"]])
          (is (not= (sync-checksum/recompute-checksum @conn)
                    (client-op/get-local-checksum test-repo)))
          (db-sync/reconcile-local-checksum! test-repo conn)
          (is (= (sync-checksum/recompute-checksum @conn)
                 (client-op/get-local-checksum test-repo))))))))

(deftest local-checksum-untouched-when-covered-commit-current-test
  (testing "an up-to-date checksum is not recomputed on reopen"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo "stale" (:max-tx @conn))
          (db-sync/reconcile-local-checksum! test-repo conn)
          (is (= "stale" (client-op/get-local-checksum test-repo))))))))

(defrecord ^:private InMemoryStorage [*disk]
  ds-storage/IStorage
  (-store [_ addr+data-seq _delete-addrs]
    (doseq [[addr data] addr+data-seq]
      (vswap! *disk assoc addr data)))
  (-restore [_ addr]
    (get @*disk addr)))

(deftest reopened-graph-keeps-max-tx-of-pipeline-transaction-test
  (testing "a transaction the worker pipeline extends spans several tx ids in 1
           stored tail entry; the graph reopened from storage keeps its :max-tx,
           so the stored checksum still covers it and the reopen does not recompute"
    (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))
          storage (->InMemoryStorage (volatile! {}))
          ;; new index nodes: storing the test graph's own db would give
          ;; addresses to nodes other tests' graphs share
          _ (d/conn-from-datoms (d/datoms @conn :eavt) (:schema @conn) {:storage storage})
          stored-conn (d/restore-conn storage)
          pipeline-before @ldb/*transact-pipeline-fn]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (ldb/transact! stored-conn [[:db/add (:db/id parent) :block/title "edited"]]
                       {:outliner-op :save-block})
        (let [max-tx (:max-tx @stored-conn)
              tail-txs (set (map :tx (last (:tx-tail @(:atom stored-conn)))))
              reopened (common-sqlite/get-storage-conn storage db-schema/schema)
              datoms-with-tx #(set (map (juxt :e :a :v :tx) (d/datoms % :eavt)))]
          (is (< 1 (count tail-txs)) "the pipeline added a d/with of its own")
          (is (= max-tx (apply max tail-txs)))
          (is (= (datoms-with-tx @stored-conn) (datoms-with-tx @reopened))
              "the replayed tail datoms keep their own tx ids")
          (is (= max-tx (:max-tx @reopened)))
          (is (every? #(<= (:tx %) (:max-tx @reopened)) (d/datoms @reopened :eavt))
              "the next tx id the reopened graph hands out is on no datom yet")
          (is (= "edited" (:block/title (d/entity @reopened (:db/id parent)))))
          ;; the reopened graph is marked synced already; a second mark would
          ;; be a transaction past the covered one
          (with-local-graph-conns reopened client-ops-conn
            (fn []
              (client-op/update-local-checksum test-repo "stale" max-tx)
              (db-sync/reconcile-local-checksum! test-repo reopened)
              (is (= "stale" (client-op/get-local-checksum test-repo))))))
        (finally
          (reset! ldb/*transact-pipeline-fn pipeline-before))))))

(defn- count-checksum-writes
  "Runs f with client-op/update-local-checksum counted; returns the count."
  [f]
  (let [writes (atom 0)
        update-local-checksum client-op/update-local-checksum]
    (with-redefs [client-op/update-local-checksum
                  (fn [& args]
                    (swap! writes inc)
                    (apply update-local-checksum args))]
      (f))
    @writes))

(deftest local-graph-edit-writes-no-checksum-test
  (testing "an edit on a graph that does not sync stores no checksum"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)]
      (with-local-graph-conns conn client-ops-conn
        (fn []
          (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
          (is (= 0 (count-checksum-writes
                    #(d/transact! conn [[:db/add (:db/id parent) :block/title "local edit"]]))))
          (is (nil? (client-op/get-local-checksum test-repo)))
          (is (nil? (client-op/get-local-checksum-covered-tx test-repo))))))))

(deftest remote-graph-edit-writes-checksum-test
  (testing "an edit on a graph that syncs keeps the stored checksum current"
    (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
          (is (= 1 (count-checksum-writes
                    #(d/transact! conn [[:db/add (:db/id parent) :block/title "remote edit"]]))))
          (is (= (sync-checksum/recompute-checksum @conn)
                 (client-op/get-local-checksum test-repo)))
          (is (= (:max-tx @conn)
                 (client-op/get-local-checksum-covered-tx test-repo))))))))

(deftest local-graph-open-does-not-recompute-checksum-test
  (testing "opening a graph that does not sync never recomputes its checksum, even when the stored one lags"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          recomputes (atom 0)
          recompute-checksum sync-checksum/recompute-checksum]
      (with-local-graph-conns conn client-ops-conn
        (fn []
          ;; stored by an app version that kept the checksum on every graph
          (client-op/update-local-checksum test-repo (recompute-checksum @conn) (:max-tx @conn))
          (d/transact! conn [[:db/add (:db/id parent) :block/title "edit after the last checksum write"]])
          (let [stored (client-op/get-local-checksum test-repo)
                covered-tx (client-op/get-local-checksum-covered-tx test-repo)]
            (is (not= covered-tx (:max-tx @conn)))
            (with-redefs [sync-checksum/recompute-checksum
                          (fn [db]
                            (swap! recomputes inc)
                            (recompute-checksum db))]
              (db-sync/reconcile-local-checksum! test-repo conn))
            (is (= 0 @recomputes))
            (is (= stored (client-op/get-local-checksum test-repo)))
            (is (= covered-tx (client-op/get-local-checksum-covered-tx test-repo)))))))))

(deftest graph-becoming-remote-starts-from-full-checksum-test
  (testing "the transaction that makes a graph remote stores a full recompute, not an update of a stale checksum"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)]
      ;; The E2EE flag is already set, so the transaction below does not flip
      ;; it; a flip recomputes the checksum on its own (update-checksum).
      (d/transact! conn [(ldb/kv :logseq.kv/graph-rtc-e2ee? false)])
      (with-local-graph-conns conn client-ops-conn
        (fn []
          ;; stored by an app version that kept the checksum on every graph,
          ;; then edits that did not update it
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (d/transact! conn [[:db/add (:db/id parent) :block/title "edit while local"]])
          (d/transact! conn [[:db/add (:db/id child1) :block/title "another edit while local"]])
          (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
          ;; the shape of upload's set-graph-sync-metadata! transaction
          (ldb/transact! conn [(ldb/kv :logseq.kv/graph-uuid (random-uuid))
                               (ldb/kv :logseq.kv/graph-remote? true)
                               (ldb/kv :logseq.kv/graph-rtc-e2ee? false)]
                         {:outliner-op :set-kvs})
          (is (= (sync-checksum/recompute-checksum @conn)
                 (client-op/get-local-checksum test-repo)))
          (is (= (:max-tx @conn)
                 (client-op/get-local-checksum-covered-tx test-repo))))))))

(deftest upload-after-local-edits-stores-and-sends-full-checksum-test
  (async done
         (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
               graph-id (str (random-uuid))
               urls (atom [])]
           (-> (with-datascript-conns
                 conn
                 client-ops-conn
                 (fn []
                   ;; stored by an app version that kept the checksum on every graph
                   (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
                   (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
                   (d/transact! conn [[:db/add (:db/id parent) :block/title "local edit before upload"]])
                   (-> (p/with-redefs [sync-upload/http-base-url (constantly "https://sync.example.test")
                                       sync-crypt/graph-e2ee? (constantly false)
                                       sync-upload/list-remote-graphs! (fn [] (p/resolved []))
                                       sync-crypt/<preflight-upload-e2ee! (fn [_repo _graph-e2ee?] (p/resolved nil))
                                       sync-util/require-auth-token! (fn [_context] nil)
                                       sync-util/fetch-json (fn [url _request _opts]
                                                              (swap! urls conj url)
                                                              (p/resolved
                                                               (if (string/ends-with? url "/graphs")
                                                                 {:graph-id graph-id :graph-e2ee? false}
                                                                 {:ok true :count 1})))
                                       sync-upload/<prepare-upload-temp-sqlite! (fn [& _] (p/resolved {:db :temp-db}))
                                       sync-upload/count-kvs-rows (constantly 1)
                                       sync-upload/fetch-kvs-rows (fn [_db last-addr _limit]
                                                                    (if (neg? last-addr)
                                                                      #js [#js [1 "content" nil]]
                                                                      #js []))
                                       sync-upload/<snapshot-upload-body (fn [rows] (p/resolved {:body rows :encoding nil}))
                                       sync-temp-sqlite/<cleanup-temp-sqlite! (fn [_temp] nil)
                                       worker-util/post-message (fn [& _] nil)]
                         (sync-upload/upload-graph! test-repo nil))
                       (p/then (fn [_]
                                 (let [recomputed (sync-checksum/recompute-checksum @conn)
                                       finished-url (some #(when (string/includes? % "finished=true") %) @urls)]
                                   (is (true? (:kv/value (d/entity @conn :logseq.kv/graph-remote?))))
                                   (is (= recomputed (client-op/get-local-checksum test-repo)))
                                   (is (= (:max-tx @conn) (client-op/get-local-checksum-covered-tx test-repo)))
                                   (is (string/includes? (str finished-url)
                                                         (str "checksum=" (js/encodeURIComponent recomputed)))))))
                       (p/catch (fn [error]
                                  (is nil (str error)))))))
               (p/finally done)))))

(deftest local-checksum-ignores-aborted-batch-transact-test
  (testing "an aborted batch transaction must not advance the stored checksum"
    (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
          (let [checksum-before (client-op/get-local-checksum test-repo)
                title-before (:block/title parent)]
            (is (thrown? js/Error
                         (ldb/batch-transact!
                          conn
                          {:outliner-op :checksum-abort-test}
                          (fn [conn]
                            (ldb/transact! conn [[:db/add (:db/id parent)
                                                  :block/title
                                                  "aborted batch title"]])
                            (throw (js/Error. "abort checksum batch"))))))
            (is (= title-before (:block/title (d/entity @conn (:db/id parent)))))
            (is (= (sync-checksum/recompute-checksum @conn)
                   checksum-before
                   (client-op/get-local-checksum test-repo)))
            (ldb/batch-transact!
             conn
             {:outliner-op :checksum-commit-test}
             (fn [conn]
               (ldb/transact! conn [[:db/add (:db/id parent)
                                     :block/title
                                     "committed batch title"]])))
            (is (= (sync-checksum/recompute-checksum @conn)
                   (client-op/get-local-checksum test-repo)))))))))

(deftest local-checksum-updates-for-final-batch-report-with-batch-flag-test
  (testing "a committed final batch tx report must update checksum even if the conn batch flag is still set"
    (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
          (try
            (swap! conn assoc :batch-tx? true)
            (d/transact! conn
                         [[:db/add (:db/id parent)
                           :block/title
                           "final batch report title"]]
                         {:outliner-op :checksum-final-batch-test
                          :batch-final-tx-report? true})
            (finally
              (swap! conn dissoc :batch-tx?)))
          (is (= (sync-checksum/recompute-checksum @conn)
                 (client-op/get-local-checksum test-repo))))))))

(deftest local-checksum-updates-non-batch-report-with-stale-batch-flag-test
  (testing "a non-batch tx report must not be skipped because conn batch state is stale"
    (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
          (try
            (swap! conn assoc :batch-tx? true)
            (d/transact! conn
                         [[:db/add (:db/id parent)
                           :block/title
                           "non-batch tx while stale batch flag is set"]]
                         {:outliner-op :checksum-stale-batch-flag-test})
            (finally
              (swap! conn dissoc :batch-tx?)))
          (is (= (sync-checksum/recompute-checksum @conn)
                 (client-op/get-local-checksum test-repo))))))))

(deftest local-checksum-updates-ldb-non-batch-report-with-stale-batch-flag-test
  (testing "ldb/transact! must not tag non-batch reports from stale conn batch state"
    (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
          (try
            (swap! conn assoc :batch-tx? true)
            (ldb/transact! conn
                           [[:db/add (:db/id parent)
                             :block/title
                             "ldb non-batch tx while stale batch flag is set"]]
                           {:outliner-op :checksum-ldb-stale-batch-flag-test})
            (finally
              (swap! conn dissoc :batch-tx?)))
          (is (= (sync-checksum/recompute-checksum @conn)
                 (client-op/get-local-checksum test-repo))))))))

(deftest batch-transact-tags-inner-tx-reports-test
  (testing "inner batch reports carry stable metadata independent from mutable conn state"
    (let [{:keys [conn parent]} (setup-parent-child)
          captured (atom [])]
      (with-datascript-conns conn nil
        (fn []
          (d/listen! conn ::capture-batch-tx-meta
                     (fn [tx-report]
                       (swap! captured conj (:tx-meta tx-report))))
          (try
            (ldb/batch-transact!
             conn
             {:outliner-op :checksum-batch-final-test}
             (fn [conn]
               (ldb/transact! conn
                              [[:db/add (:db/id parent)
                                :block/title
                                "inner batch report title"]]
                              {:outliner-op :checksum-inner-batch-test})))
            (finally
              (d/unlisten! conn ::capture-batch-tx-meta)))
          (let [[inner final] @captured]
            (is (:batch-tx-report? inner))
            (is (not (:batch-final-tx-report? inner)))
            (is (:batch-final-tx-report? final))
            (is (not (:batch-tx-report? final)))))))))

(deftest remote-batch-drops-follow-up-ops-for-stale-created-block-test
  (testing "remote txs later in the same batch should not apply ops for an entity dropped as stale"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          page-id (:db/id (:block/page parent))
          missing-parent-uuid (random-uuid)
          stale-child-uuid (random-uuid)
          now 1783110501711
          client (test-sync-client)
          remote-txs [{:t 1
                       :outliner-op :insert-blocks
                       :tx-data [[:db/add "stale-child" :block/uuid stale-child-uuid]
                                 [:db/add "stale-child" :block/title "stale child"]
                                 [:db/add "stale-child" :block/parent [:block/uuid missing-parent-uuid]]
                                 [:db/add "stale-child" :block/page page-id]
                                 [:db/add "stale-child" :block/order "a0"]
                                 [:db/add "stale-child" :block/created-at now]
                                 [:db/add "stale-child" :block/updated-at now]]}
                      {:t 2
                       :outliner-op :save-block
                       :tx-data [[:db/add [:block/uuid stale-child-uuid]
                                  :block/title
                                  "stale child update"]]}]]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (with-silenced-console-error
            (fn []
              (is (= :ok
                     (try
                       (sync-apply/apply-remote-txs! test-repo client remote-txs)
                       :ok
                       (catch :default _error
                         :thrown))))))
          (is (nil? (d/entity @conn [:block/uuid stale-child-uuid])))
          (is (= (sync-checksum/recompute-checksum @conn)
                 (client-op/get-local-checksum test-repo))))))))

(deftest first-local-block-after-upload-keeps-server-checksum-in-sync-test
  (testing "the first local block tx after upload keeps server and client checksums equal"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          server-conn (d/conn-from-db @conn)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [parent-id (:db/id parent)
                block-uuid (random-uuid)]
            (outliner-core/insert-blocks! conn
                                          [{:block/title "Uploaded graph block"
                                            :block/uuid block-uuid}]
                                          (d/entity @conn parent-id)
                                          {:sibling? false
                                           :keep-uuid? true})
            (let [tx-entries (->> (#'sync-apply/pending-txs test-repo)
                                  (mapv (fn [{:keys [tx outliner-op]}]
                                          {:tx (sqlite-util/write-transit-str
                                                (->> tx
                                                     (db-normalize/remove-retract-entity-ref @conn)
                                                     distinct
                                                     vec))
                                           :outliner-op outliner-op})))]
              (doseq [tx-entry tx-entries]
                (#'sync-handler/apply-tx-entry! server-conn tx-entry))
              (is (= (sync-checksum/recompute-checksum @conn)
                     (sync-checksum/recompute-checksum @server-conn))))))))))

(deftest first-page-and-block-after-upload-keeps-server-checksum-in-sync-test
  (testing "creating the first page and first block after upload keeps server and client checksums equal"
    (let [conn (db-test/create-conn)
          client-ops-conn (new-client-ops-db)
          server-conn (d/conn-from-db @conn)
          page-uuid (random-uuid)
          block-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (worker-page/create! conn "Fresh Sync Page" :uuid page-uuid)
          (outliner-core/insert-blocks! conn
                                        [{:block/title "Fresh graph block"
                                          :block/uuid block-uuid}]
                                        (d/entity @conn [:block/uuid page-uuid])
                                        {:sibling? false
                                         :keep-uuid? true})
          (let [tx-entries (->> (#'sync-apply/pending-txs test-repo)
                                (mapv (fn [{:keys [tx outliner-op]}]
                                        {:tx (sqlite-util/write-transit-str
                                              (->> tx
                                                   (db-normalize/remove-retract-entity-ref @conn)
                                                   distinct
                                                   vec))
                                         :outliner-op outliner-op})))]
            (doseq [tx-entry tx-entries]
              (#'sync-handler/apply-tx-entry! server-conn tx-entry))
            (is (= (sync-checksum/recompute-checksum @conn)
                   (sync-checksum/recompute-checksum @server-conn)))))))))

(deftest journal-title-migration-survives-sync-rebase-test
  (async done
    (let [conn (db-test/create-conn-with-blocks [{:page {:build/journal 20241216}}])
          journal-id (:db/id (ldb/get-journal-page-by-day @conn 20241216))
          updated-at 1734393600000
          client-ops-conn (new-client-ops-db)
          server-sql (make-storage-sql)]
      (d/transact! conn [[:db/add journal-id :block/title "Dec 16th, 2024"]
                         [:db/add journal-id :block/name "dec 16th, 2024"]
                         [:db/retract journal-id :block/created-at]
                         [:db/add journal-id :block/updated-at updated-at]
                         [:db/add :logseq.class/Journal :logseq.property.journal/title-format "yyyy-MM-dd"]
                         [:db/add :logseq.kv/schema-version :kv/value {:major 65 :minor 35}]])
      (let [server-conn (d/conn-from-datoms (d/datoms @conn :eavt) (d/schema @conn)
                                           {:storage (sync-storage/new-sqlite-storage server-sql)})
            server #js {:sql server-sql :conn server-conn :schema-ready true}]
        (-> (with-datascript-conns
              conn client-ops-conn
              (fn []
                ;; Graph startup queues migration reports before attaching its listeners.
                (d/unlisten! conn ::listen-db)
                (p/let [_ (#'db-core/<handle-migrate-result-local-txs! test-repo (db-migrate/migrate conn))
                        _ (is (= #{:db-migrate} (set (map :outliner-op (sync-apply/pending-txs test-repo)))))
                        _ (#'sync-apply/apply-remote-txs! test-repo nil
                                                        [{:tx-data [{:db/ident :logseq.kv/graph-remote?
                                                                     :kv/value true}]}])]
                  (let [entries (mapv (fn [{:keys [tx tx-id outliner-op]}]
                                        {:tx (sqlite-util/write-transit-str tx)
                                         :tx-id tx-id
                                         :outliner-op outliner-op})
                                      (sync-apply/pending-txs test-repo))
                        response (with-redefs [ws/broadcast! (fn [& _] nil)]
                                   (sync-handler/handle-tx-batch! server nil entries 0))]
                    (is (= "tx/batch/ok" (:type response)) (pr-str (:error-detail response)))
                    (is (= "2024-12-16" (:block/title (d/entity @server-conn journal-id))))
                    (doseq [db [@conn @server-conn]]
                      (let [journal (d/entity db journal-id)]
                        (is (= updated-at (:block/created-at journal)))
                        (is (= updated-at (:block/updated-at journal)))))))))
            (p/catch (fn [error] (is false (str error))))
            (p/finally (fn []
                         (.close client-ops-conn)
                         (.close server-sql)
                         (done))))))))

(deftest snapshot-roundtrip-first-page-and-block-after-upload-keeps-server-checksum-in-sync-test
  (testing "freshly uploaded graph storage roundtrip keeps the first page/block tx in sync"
    (let [local-sql (make-storage-sql)
          server-sql (make-storage-sql)]
      (try
        (let [base-conn (db-test/create-conn)
              local-conn (d/conn-from-datoms (d/datoms @base-conn :eavt)
                                            (d/schema @base-conn)
                                            {:storage (sync-storage/new-sqlite-storage local-sql)})
              client-ops-conn (new-client-ops-db)
              _ (#'sync-handler/import-snapshot-rows! server-sql "kvs" (kvs-rows local-sql))
              server-conn (sync-storage/open-conn server-sql)
              page-uuid (random-uuid)
              block-uuid (random-uuid)
              server-self #js {:sql server-sql :conn server-conn :schema-ready true}]
          (with-datascript-conns local-conn client-ops-conn
            (fn []
              (worker-page/create! local-conn "Fresh Sync Page" :uuid page-uuid)
              (outliner-core/insert-blocks! local-conn
                                            [{:block/title "Fresh graph block"
                                              :block/uuid block-uuid}]
                                            (d/entity @local-conn [:block/uuid page-uuid])
                                            {:sibling? false :keep-uuid? true})
              (let [sanitize-tx (fn [tx]
                                  (->> tx
                                       (db-normalize/remove-retract-entity-ref @local-conn)
                                       distinct
                                       vec))
                    tx-entries (mapv (fn [{:keys [tx outliner-op]}]
                                       {:tx (sqlite-util/write-transit-str (sanitize-tx tx))
                                        :outliner-op outliner-op})
                                     (#'sync-apply/pending-txs test-repo))
                    response (with-redefs [ws/broadcast! (fn [& _] nil)]
                               (sync-handler/handle-tx-batch! server-self nil tx-entries 0))]
                (is (= "tx/batch/ok" (:type response)))
                (is (= (sync-checksum/recompute-checksum @local-conn)
                       (sync-checksum/recompute-checksum @server-conn)))))))
        (finally
          (.close local-sql)
          (.close server-sql))))))

(defn- client-op-tx-row-count
  [db]
  (aget (sqlite-get-row db "select count(*) as c from client_ops where kind = 'tx'") "c"))

(defn- latest-undo-data
  []
  (some #(when (= ::undo-redo/db-transact (first %)) (second %))
        (last (:undo-ops (undo-redo/get-debug-state test-repo)))))

(defn- save-title!
  [conn block-uuid title]
  (apply-ops! conn
              [[:save-block [{:block/uuid block-uuid :block/title title} {}]]]
              local-tx-meta))

(deftest local-graph-edit-writes-no-sync-record-test
  (testing "an edit on a graph that does not sync writes no client-op row; its undo and redo work from the entry"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)
          title #(:block/title (d/entity @conn [:block/uuid child-uuid]))]
      (with-local-graph-conns conn client-ops-conn
        (fn []
          (save-title! conn child-uuid "local edit")
          (is (= 0 (client-op-tx-row-count client-ops-conn)))
          (is (empty? (#'sync-apply/pending-txs test-repo)))
          (is (= 0 (client-op/get-pending-local-tx-count test-repo)))
          (is (= 1 (count (:undo-ops (undo-redo/get-debug-state test-repo)))))
          (is (seq (:tx-datoms (latest-undo-data))))
          (is (map? (undo-redo/undo test-repo)))
          (is (= "child 1" (title)))
          (is (map? (undo-redo/redo test-repo)))
          (is (= "local edit" (title)))
          (is (= 0 (client-op-tx-row-count client-ops-conn))))))))

(deftest local-graph-edit-builds-no-upload-data-test
  (testing "an edit on a graph that does not sync builds no normalized or reversed upload data"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          built (atom 0)
          normalize db-normalize/normalize-tx-data]
      (with-local-graph-conns conn client-ops-conn
        (fn []
          (with-redefs [db-normalize/normalize-tx-data (fn [& args] (swap! built inc) (apply normalize args))]
            (save-title! conn (:block/uuid child1) "local edit"))
          (is (= 0 @built))
          (is (= 1 (count (:undo-ops (undo-redo/get-debug-state test-repo))))))))))

(deftest graph-with-a-remote-id-writes-sync-records-test
  (testing "a graph sync attached to a remote graph by name, or downloaded by an app version that did not set the remote flag, has the remote id and no flag; its edits are pending rows the client uploads"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)]
      (with-local-graph-conns conn client-ops-conn
        (fn []
          (client-op/update-graph-uuid test-repo (str (random-uuid)))
          (is (nil? (ldb/get-key-value @conn :logseq.kv/graph-remote?)))
          (save-title! conn child-uuid "edit after attaching")
          (let [[row :as pending] (#'sync-apply/pending-txs test-repo)]
            (is (= 1 (count pending)))
            (is (= 1 (client-op/get-pending-local-tx-count test-repo)))
            (is (= :save-block (ffirst (:forward-outliner-ops row))))
            (is (nil? (:tx-datoms (latest-undo-data))))))))))

(deftest remote-graph-edit-writes-sync-record-test
  (testing "an edit on a graph that syncs writes its client-op row, and undo takes the entry's ops from it"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)
          title #(:block/title (d/entity @conn [:block/uuid child-uuid]))]
      (mark-graph-synced! conn)
      (with-datascript-conns conn client-ops-conn
        (fn []
          (save-title! conn child-uuid "synced edit")
          (let [[row :as pending] (#'sync-apply/pending-txs test-repo)
                data (latest-undo-data)]
            (is (= 1 (count pending)))
            (is (= 1 (client-op/get-pending-local-tx-count test-repo)))
            (is (= :save-block (ffirst (:forward-outliner-ops row))))
            (is (= (:tx-id row) (:db-sync/tx-id data)))
            (is (nil? (:tx-datoms data)))
            (is (= :save-block (ffirst (:db-sync/forward-outliner-ops data)))))
          (is (map? (undo-redo/undo test-repo)))
          (is (= "child 1" (title))))))))

(deftest local-graph-keeps-existing-sync-records-test
  (testing "rows written before this change stay on a graph that does not sync, pending, and no new row joins them"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          old-tx-id (random-uuid)]
      (with-local-graph-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs! test-repo
                               [{:db-sync/tx-id old-tx-id
                                 :db-sync/created-at 1
                                 :db-sync/outliner-op :save-block
                                 :db-sync/normalized-tx-data [[:db/add [:block/uuid (:block/uuid child1)] :block/title "old"]]}])
          (is (= 1 (client-op/get-pending-local-tx-count test-repo)))
          (save-title! conn (:block/uuid child1) "local edit")
          (client-op/cleanup-finished-history-ops! test-repo #{})
          (is (= 1 (client-op-tx-row-count client-ops-conn)))
          (is (= 1 (aget (client-op-tx-row client-ops-conn old-tx-id) "pending")))
          (is (= [old-tx-id] (mapv :tx-id (#'sync-apply/pending-txs test-repo))))
          (is (= 1 (client-op/get-pending-local-tx-count test-repo))))))))

(deftest upload-ends-undo-history-recorded-without-sync-record-test
  (testing "the upload that makes a graph sync ends the undo history recorded while it did not; later edits get a row and undo by it"
    (async done
           (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
                 child-uuid (:block/uuid child1)
                 title #(:block/title (d/entity @conn [:block/uuid child-uuid]))
                 stacks #(mapv count ((juxt :undo-ops :redo-ops) (undo-redo/get-debug-state test-repo)))
                 graph-id (str (random-uuid))]
             (-> (with-local-graph-conns
                   conn
                   client-ops-conn
                   (fn []
                     ;; the app's listener, which sees the upload's metadata transaction
                     (d/unlisten! conn ::listen-db)
                     (db-listener/listen-db-changes! test-repo conn :handler-keys [:db-sync])
                     (save-title! conn child-uuid "local 1")
                     (save-title! conn child-uuid "local 2")
                     (is (map? (undo-redo/undo test-repo)))
                     (is (= [1 1] (stacks)))
                     (is (= 0 (client-op-tx-row-count client-ops-conn)))
                     (-> (p/with-redefs [sync-upload/http-base-url (constantly "https://sync.example.test")
                                         sync-crypt/graph-e2ee? (constantly false)
                                         sync-upload/list-remote-graphs! (fn [] (p/resolved []))
                                         sync-crypt/<preflight-upload-e2ee! (fn [_repo _graph-e2ee?] (p/resolved nil))
                                         sync-util/require-auth-token! (fn [_context] nil)
                                         sync-util/fetch-json (fn [url _request _opts]
                                                                (p/resolved
                                                                 (if (string/ends-with? url "/graphs")
                                                                   {:graph-id graph-id :graph-e2ee? false}
                                                                   {:ok true :count 1})))
                                         sync-upload/<prepare-upload-temp-sqlite! (fn [& _] (p/resolved {:db :temp-db}))
                                         sync-upload/count-kvs-rows (constantly 1)
                                         sync-upload/fetch-kvs-rows (fn [_db last-addr _limit]
                                                                      (if (neg? last-addr)
                                                                        #js [#js [1 "content" nil]]
                                                                        #js []))
                                         sync-upload/<snapshot-upload-body (fn [rows] (p/resolved {:body rows :encoding nil}))
                                         sync-temp-sqlite/<cleanup-temp-sqlite! (fn [_temp] nil)
                                         worker-util/post-message (fn [& _] nil)]
                           (sync-upload/upload-graph! test-repo nil))
                         (p/then (fn [_]
                                   (is (true? (:kv/value (d/entity @conn :logseq.kv/graph-remote?))))
                                   (is (= [0 0] (stacks)))
                                   (is (= ::undo-redo/empty-undo-stack (undo-redo/undo test-repo)))
                                   (is (= "local 1" (title)))
                                   (save-title! conn child-uuid "synced")
                                   (is (= 1 (count (#'sync-apply/pending-txs test-repo))))
                                   (is (nil? (:tx-datoms (latest-undo-data))))
                                   (is (map? (undo-redo/undo test-repo)))
                                   (is (= "local 1" (title)))))
                         (p/catch (fn [error]
                                    (is nil (str error))))
                         (p/finally (fn []
                                      (d/unlisten! conn :frontend.worker.db-listener/listen-db-changes!))))))
                 (p/finally done))))))

(deftest reaction-add-enqueues-pending-sync-tx-test
  (testing "adding a reaction should enqueue tx for db-sync"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:toggle-reaction [(:block/uuid parent) "+1" nil]]]
                      local-tx-meta)
          (let [pending (#'sync-apply/pending-txs test-repo)
                txs (mapcat :tx pending)]
            (is (seq pending))
            (is (= :toggle-reaction (:outliner-op (first pending))))
            (is (some (fn [tx]
                        (and (vector? tx)
                             (= :db/add (first tx))
                             (= :logseq.property.reaction/emoji-id (nth tx 2 nil))
                             (= "+1" (nth tx 3 nil))))
                      txs))))))))

(deftest db-migration-tx-enqueues-db-migrate-pending-op-test
  (testing "db migration txs keep a sync-visible marker"
    (let [conn (db-test/create-conn)
          client-ops-conn (new-client-ops-db)
          block-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (ldb/transact! conn
                         [[:db/add -1 :block/uuid block-uuid]
                          [:db/add -1 :block/title "migration-only"]]
                         {:db-migrate? true
                          :skip-validate-db? true})
          (let [pending (#'sync-apply/pending-txs test-repo)]
            (is (= 1 (count pending)))
            (is (= :db-migrate (:outliner-op (first pending))))))))))

(deftest rename-page-enqueues-canonical-save-block-pending-op-test
  (testing "rename-page is persisted as canonical save-block op"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          page-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (worker-page/create! conn "Rename Me" :uuid page-uuid)
          (apply-ops! conn
                      [[:rename-page [page-uuid "Renamed"]]]
                      local-tx-meta)
          (let [{:keys [forward-outliner-ops]} (last (#'sync-apply/pending-txs test-repo))]
            (is (= :save-block (ffirst forward-outliner-ops)))
            (is (= {:block/uuid page-uuid
                    :block/title "Renamed"}
                   (first (second (first forward-outliner-ops)))))))))))

(deftest move-blocks-up-down-enqueues-canonical-move-blocks-pending-op-test
  (testing "move-blocks-up-down is persisted as semantic move-blocks-up-down op"
    (let [{:keys [conn client-ops-conn child2]} (setup-parent-child)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:move-blocks-up-down [[(:db/id child2)] true]]]
                      local-tx-meta)
          (let [{:keys [forward-outliner-ops]} (first (#'sync-apply/pending-txs test-repo))
                [op [ids up?]] (first forward-outliner-ops)]
            (is (= :move-blocks-up-down op))
            (is (seq ids))
            (is (= true up?))))))))

(deftest indent-outdent-enqueues-canonical-move-blocks-pending-op-test
  (testing "indent-outdent-blocks is persisted as canonical move-blocks op"
    (let [{:keys [conn client-ops-conn child2]} (setup-parent-child)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:indent-outdent-blocks [[(:db/id child2)] true {}]]]
                      local-tx-meta)
          (let [{:keys [forward-outliner-ops]} (first (#'sync-apply/pending-txs test-repo))
                [_ [_ target-id opts]] (first forward-outliner-ops)]
            (is (= :move-blocks (ffirst forward-outliner-ops)))
            (is (some? target-id))
            (is (contains? opts :sibling?))
            (is (nil? (:source-op opts)))))))))

(deftest indent-outdent-direct-outdent-last-child-builds-forward-and-inverse-move-history-test
  (testing "direct outdent on last child builds concrete move forward/inverse ops with ui outliner-op metadata"
    (let [{:keys [conn client-ops-conn parent child2 child3]} (setup-parent-child)
          tx-meta (assoc local-tx-meta :outliner-op :move-blocks)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:indent-outdent-blocks [[(:db/id child3)] false {:parent-original nil
                                                                         :logical-outdenting? nil}]]]
                      tx-meta)
          (let [source-row (first (#'sync-apply/pending-txs test-repo))
                forward-ops (:forward-outliner-ops source-row)
                inverse-ops (:inverse-outliner-ops source-row)]
            (is (= :move-blocks (ffirst forward-ops)))
            (is (= [(:block/uuid child3)]
                   (get-in forward-ops [0 1 0])))
            (is (= (:block/uuid parent)
                   (get-in forward-ops [0 1 1])))
            (is (= true (get-in forward-ops [0 1 2 :sibling?])))
            (is (= :move-blocks (ffirst inverse-ops)))
            (is (= [(:block/uuid child3)]
                   (get-in inverse-ops [0 1 0])))
            (is (= (:block/uuid child2)
                   (get-in inverse-ops [0 1 1])))
            (is (= true (get-in inverse-ops [0 1 2 :sibling?])))))))))

(deftest indent-outdent-direct-outdent-with-right-sibling-persists-semantic-move-history-test
  (testing "direct outdent with right siblings persists concrete semantic move forward/inverse ops"
    (let [{:keys [conn client-ops-conn parent child1 child2]} (setup-parent-child)
          tx-meta (assoc local-tx-meta :outliner-op :move-blocks)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:indent-outdent-blocks [[(:db/id child2)] false {:parent-original nil
                                                                         :logical-outdenting? nil}]]]
                      tx-meta)
          (let [source-row (first (#'sync-apply/pending-txs test-repo))
                forward-ops (:forward-outliner-ops source-row)
                inverse-ops (:inverse-outliner-ops source-row)]
            (is (= :move-blocks (ffirst forward-ops)))
            (is (= [(:block/uuid child2)]
                   (get-in forward-ops [0 1 0])))
            (is (= (:block/uuid parent)
                   (get-in forward-ops [0 1 1])))
            (is (= true (get-in forward-ops [0 1 2 :sibling?])))
            (is (= :move-blocks (ffirst inverse-ops)))
            (is (= [(:block/uuid child2)]
                   (get-in inverse-ops [0 1 0])))
            (is (= (:block/uuid child1)
                   (get-in inverse-ops [0 1 1])))
            (is (= true (get-in inverse-ops [0 1 2 :sibling?])))))))))

(deftest indent-outdent-direct-outdent-undo-restores-right-sibling-parent-test
  (testing "undo after direct outdent restores right sibling parent to original parent"
    (let [{:keys [conn client-ops-conn parent child2 child3]} (setup-parent-child)
          parent-uuid (:block/uuid parent)
          child2-uuid (:block/uuid child2)
          child3-uuid (:block/uuid child3)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:indent-outdent-blocks [[(:db/id child2)] false {:parent-original nil
                                                                         :logical-outdenting? nil}]]]
                      local-tx-meta)
          (let [source-row (first (#'sync-apply/pending-txs test-repo))
                source-tx-id (:tx-id source-row)
                child3-after-outdent (d/entity @conn [:block/uuid child3-uuid])]
            (is (= child2-uuid
                   (:block/uuid (:block/parent child3-after-outdent))))
            (let [undo-result (#'sync-apply/apply-history-action! test-repo source-tx-id true {})
                  child2-after-undo (d/entity @conn [:block/uuid child2-uuid])
                  child3-after-undo (d/entity @conn [:block/uuid child3-uuid])]
              (is (= true (:applied? undo-result)))
              (is (= parent-uuid
                     (:block/uuid (:block/parent child2-after-undo))))
              (is (= parent-uuid
                     (:block/uuid (:block/parent child3-after-undo)))))))))))

(deftest indent-outdent-undo-enqueues-concrete-move-blocks-history-test
  (testing "indent-outdent outdent-path persists concrete semantic move history and undo/redo replays without invalid entities"
    (let [{:keys [conn client-ops-conn child2]} (setup-parent-child)
          prev-invalid-callback @ldb/*transact-invalid-callback
          invalid-payload* (atom nil)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! ldb/*transact-invalid-callback
                  (fn [tx-report errors]
                    (reset! invalid-payload* {:tx-meta (:tx-meta tx-report)
                                              :errors errors})))
          (try
            (apply-ops! conn
                        [[:indent-outdent-blocks [[(:db/id child2)] false {:parent-original nil
                                                                           :logical-outdenting? nil}]]]
                        local-tx-meta)
            (let [source-row (first (#'sync-apply/pending-txs test-repo))
                  source-tx-id (:tx-id source-row)
                  undo-result (#'sync-apply/apply-history-action! test-repo source-tx-id true {})
                  redo-result (#'sync-apply/apply-history-action! test-repo source-tx-id false {})]
              (is (= :move-blocks (ffirst (:forward-outliner-ops source-row))))
              (is (= true (:applied? undo-result)))
              (is (= true (:applied? redo-result)))
              (is (nil? @invalid-payload*))
              (is (= "child 2" (:block/title (d/entity @conn (:db/id child2))))))
            (finally
              (reset! ldb/*transact-invalid-callback prev-invalid-callback))))))))

(deftest enqueue-local-tx-preserves-existing-tx-id-test
  (testing "local tx persistence reuses tx-id already attached to tx-meta"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          _ (mark-graph-synced! conn)
          tx-id (random-uuid)
          tx-report (d/with @conn
                            [[:db/add (:db/id child1) :block/title "stable tx id"]]
                            (assoc local-tx-meta
                                   :db-sync/tx-id tx-id
                                   :outliner-op :save-block))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (db-sync/enqueue-local-tx! test-repo tx-report)
          (let [{persisted-tx-id :tx-id} (first (#'sync-apply/pending-txs test-repo))]
            (is (= tx-id persisted-tx-id))))))))

(deftest handle-local-tx-enqueues-asset-op-for-local-asset-checksum-test
  (testing "local asset checksum transactions should create pending asset upload ops"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          asset-uuid (random-uuid)
          tx-report (d/with @conn
                            [{:block/uuid asset-uuid
                              :block/title "asset.png"
                              :logseq.property.asset/type "png"
                              :logseq.property.asset/checksum "sha-256-value"}]
                            (assoc local-tx-meta :outliner-op :save-block))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (sync-apply/handle-local-tx! test-repo tx-report)
          (let [asset-op (first (client-op/get-all-asset-ops test-repo))]
            (is (= 1 (client-op/get-unpushed-asset-ops-count test-repo)))
            (is (= asset-uuid (get-in asset-op [:update-asset 2 :block-uuid])))
            (is (= :update-asset (first (:update-asset asset-op))))))))))

(defn- process-pending-asset-op!
  [asset-uuid]
  (client-op/add-asset-ops test-repo [[:update-asset 10 {:block-uuid asset-uuid}]])
  (let [fail-fast-called? (atom false)
        broadcast-count (atom 0)
        asset-op (first (client-op/get-all-asset-ops test-repo))]
    (#'sync-assets/process-asset-op!
     test-repo
     "graph-id"
     asset-op
     {:current-client-f (constantly {:repo test-repo})
      :broadcast-rtc-state!-f (fn [_client] (swap! broadcast-count inc))
      :fail-fast-f (fn [tag data]
                     (reset! fail-fast-called? true)
                     (throw (ex-info (name tag) data)))})
    {:fail-fast-called? @fail-fast-called?
     :broadcast-count @broadcast-count
     :pending-count (client-op/get-unpushed-asset-ops-count test-repo)}))

(deftest process-asset-op-drops-update-when-asset-entity-is-missing-test
  (testing "stale asset upload ops should not block sync when the entity no longer exists"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          asset-uuid (random-uuid)]
      (with-datascript-conns
        conn
        client-ops-conn
        (fn []
          (let [result (process-pending-asset-op! asset-uuid)]
            (is (false? (:fail-fast-called? result)))
            (is (= 1 (:broadcast-count result)))
            (is (= 0 (:pending-count result)))))))))

(deftest process-asset-op-drops-update-when-asset-type-is-missing-test
  (testing "asset upload ops should be dropped when the entity is missing asset type"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          asset-uuid (random-uuid)]
      (d/transact! conn [{:block/uuid asset-uuid
                          :block/title "asset-without-type"
                          :logseq.property.asset/checksum "sha-256-value"}])
      (with-datascript-conns
        conn
        client-ops-conn
        (fn []
          (let [result (process-pending-asset-op! asset-uuid)]
            (is (false? (:fail-fast-called? result)))
            (is (= 1 (:broadcast-count result)))
            (is (= 0 (:pending-count result)))))))))

(deftest process-asset-op-drops-update-when-asset-checksum-is-missing-test
  (testing "asset upload ops should be dropped when the entity is missing checksum"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          asset-uuid (random-uuid)]
      (d/transact! conn [{:block/uuid asset-uuid
                          :block/title "asset.png"
                          :logseq.property.asset/type "png"}])
      (with-datascript-conns
        conn
        client-ops-conn
        (fn []
          (let [result (process-pending-asset-op! asset-uuid)]
            (is (false? (:fail-fast-called? result)))
            (is (= 1 (:broadcast-count result)))
            (is (= 0 (:pending-count result)))))))))

(deftest process-asset-op-drops-update-when-required-asset-attributes-are-blank-test
  (testing "asset upload ops should be dropped when required attributes are blank"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          asset-uuid (random-uuid)]
      (d/transact! conn [{:block/uuid asset-uuid
                          :block/title "asset.png"
                          :logseq.property.asset/type "png"
                          :logseq.property.asset/checksum ""}])
      (with-datascript-conns
        conn
        client-ops-conn
        (fn []
          (let [result (process-pending-asset-op! asset-uuid)]
            (is (false? (:fail-fast-called? result)))
            (is (= 1 (:broadcast-count result)))
            (is (= 0 (:pending-count result)))))))))

(deftest process-asset-op-settles-external-attachment-without-local-file-test
  (async done
         (let [{:keys [conn client-ops-conn]} (setup-parent-child)
               asset-uuid (random-uuid)]
           (d/transact! conn [{:block/uuid asset-uuid
                               :block/title "External attachment"
                               :logseq.property.asset/type "pdf"
                               :logseq.property.asset/checksum "external-sha-256"
                               :logseq.property.asset/external-url "https://example.test/attachment.pdf"}])
           (-> (with-datascript-conns
                 conn
                 client-ops-conn
                 (fn []
                   (p/with-redefs [sync-assets/upload-remote-asset!
                                   (fn [& _]
                                     (p/rejected (ex-info "read-asset failed"
                                                          {:type :rtc.exception/read-asset-failed})))]
                     (client-op/add-asset-ops test-repo [[:update-asset 10 {:block-uuid asset-uuid}]])
                     (p/let [_ (sync-assets/process-asset-ops!
                                 test-repo
                                 {:graph-id "graph-id"}
                                 {:current-client-f (constantly nil)
                                  :fail-fast-f (fn [tag data]
                                                 (throw (ex-info (name tag) data)))})]
                       (is (zero? (client-op/get-unpushed-asset-ops-count test-repo)))))))
               (p/catch (fn [error] (is false (str error))))
               (p/finally done)))))

(deftest process-asset-ops-retries-missing-file-without-blocking-later-ops-test
  (async done
         (let [{:keys [conn client-ops-conn]} (setup-parent-child)
               repo (str test-repo "-asset-retry")
               missing-asset-uuid (random-uuid)
               later-asset-uuid (random-uuid)
               read-error (ex-info "read-asset failed"
                                   {:type :rtc.exception/read-asset-failed})
               restored? (atom false)
               upload-calls (atom [])
               broadcast-count (atom 0)
               get-datascript-conn worker-state/get-datascript-conn
               get-client-ops-conn worker-state/get-client-ops-conn]
           (d/transact! conn [{:block/uuid missing-asset-uuid
                               :block/title "missing.pdf"
                               :logseq.property.asset/type "pdf"
                               :logseq.property.asset/checksum "missing-sha-256"
                               :block/tags #{:logseq.class/Asset}}
                              {:block/uuid later-asset-uuid
                               :block/title "later.pdf"
                               :logseq.property.asset/type "pdf"
                               :logseq.property.asset/checksum "later-sha-256"
                               :block/tags #{:logseq.class/Asset}}])
           (letfn [(process-asset-ops! []
                     (#'sync-assets/process-asset-ops!
                      repo
                      {:graph-id "graph-id"}
                      {:current-client-f (constantly {:repo repo})
                       :broadcast-rtc-state!-f (fn [_client] (swap! broadcast-count inc))
                       :fail-fast-f (fn [tag data]
                                      (throw (ex-info (name tag) data)))}))]
             (-> (p/with-redefs [worker-state/get-datascript-conn
                                 (fn [repo*]
                                   (if (= repo repo*)
                                     conn
                                     (get-datascript-conn repo*)))
                                 worker-state/get-client-ops-conn
                                 (fn [repo*]
                                   (if (= repo repo*)
                                     client-ops-conn
                                     (get-client-ops-conn repo*)))
                                 sync-assets/upload-remote-asset!
                                 (fn [_repo _graph-id asset-uuid _asset-type _checksum]
                                   (swap! upload-calls conj asset-uuid)
                                   (if (and (= missing-asset-uuid asset-uuid)
                                            (not @restored?))
                                     (p/rejected read-error)
                                     (p/resolved nil)))
                                 ldb/transact!
                                 (fn [conn* tx-data _tx-meta]
                                   (d/transact! conn* tx-data))]
                   (client-op/add-asset-ops repo [[:update-asset 10 {:block-uuid missing-asset-uuid}]
                                                  [:update-asset 11 {:block-uuid later-asset-uuid}]])
                   (p/let [_ (process-asset-ops!)
                           pending-after-missing (client-op/get-unpushed-asset-ops-count repo)
                           later-remote-metadata (:logseq.property.asset/remote-metadata
                                                  (d/entity @conn [:block/uuid later-asset-uuid]))
                           _ (reset! restored? true)
                           _ (process-asset-ops!)
                           pending-after-retry (client-op/get-unpushed-asset-ops-count repo)]
                     {:pending-after-missing pending-after-missing
                      :later-remote-metadata later-remote-metadata
                      :pending-after-retry pending-after-retry}))
                 (p/then
                  (fn [{:keys [pending-after-missing later-remote-metadata pending-after-retry]}]
                    (is (= [missing-asset-uuid later-asset-uuid missing-asset-uuid] @upload-calls))
                    (is (= 1 pending-after-missing))
                    (is (= {:checksum "later-sha-256" :type "pdf"} later-remote-metadata))
                    (is (= 0 pending-after-retry))
                    (is (= {:checksum "missing-sha-256" :type "pdf"}
                           (:logseq.property.asset/remote-metadata
                            (d/entity @conn [:block/uuid missing-asset-uuid]))))
                    (is (= 3 @broadcast-count))))
                 (p/catch
                  (fn [error]
                    (is false (str "unexpected error: " error))))
                 (p/finally done))))))

(deftest apply-history-action-does-not-reuse-original-tx-id-test
  (testing "undo/redo history actions should not overwrite the original pending tx row"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:save-block [{:block/uuid child-uuid
                                      :block/title "hello"} nil]]]
                      local-tx-meta)
          (let [{:keys [tx-id]} (first (#'sync-apply/pending-txs test-repo))]
            (let [{:keys [applied? history-tx-id]} (#'sync-apply/apply-history-action! test-repo
                                                                                       tx-id
                                                                                       true
                                                                                       {:db-sync/tx-id tx-id})]
              (is (= true applied?))
              (is (uuid? history-tx-id))
              (is (not= tx-id history-tx-id)))
            (let [pending (#'sync-apply/pending-txs test-repo)]
              (is (= 2 (count pending)))
              (is (= 2 (count (distinct (map :tx-id pending)))))
              (is (= "hello"
                     (get-in (#'sync-apply/pending-tx-by-id test-repo tx-id)
                             [:forward-outliner-ops 0 1 0 :block/title]))))))))))

(deftest apply-history-action-preserves-source-forward-inverse-ops-test
  (testing "undo/redo history actions should preserve source forward/inverse ops and create new tx rows"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:save-block [{:block/uuid child-uuid
                                      :block/title "hello"} nil]]]
                      local-tx-meta)
          (let [{source-tx-id :tx-id} (first (#'sync-apply/pending-txs test-repo))]
            (let [{undo-applied? :applied?
                   undo-history-tx-id :history-tx-id}
                  (#'sync-apply/apply-history-action! test-repo
                                                      source-tx-id
                                                      true
                                                      {})]
              (is (= true undo-applied?))
              (is (uuid? undo-history-tx-id))
              (is (not= source-tx-id undo-history-tx-id)))
            (let [source-pending (#'sync-apply/pending-tx-by-id test-repo source-tx-id)
                  pending-after-undo (#'sync-apply/pending-txs test-repo)
                  undo-pending (first (filter #(not= source-tx-id (:tx-id %)) pending-after-undo))]
              (is (= 2 (count pending-after-undo)))
              (is (some? undo-pending))
              (is (= "hello"
                     (get-in source-pending [:forward-outliner-ops 0 1 0 :block/title])))
              (is (= "child 1"
                     (get-in source-pending [:inverse-outliner-ops 0 1 0 :block/title])))
              (is (= "child 1"
                     (get-in undo-pending [:forward-outliner-ops 0 1 0 :block/title])))
              (is (= "hello"
                     (get-in undo-pending [:inverse-outliner-ops 0 1 0 :block/title]))))
            (let [{redo-applied? :applied?
                   redo-history-tx-id :history-tx-id}
                  (#'sync-apply/apply-history-action! test-repo
                                                      source-tx-id
                                                      false
                                                      {})]
              (is (= true redo-applied?))
              (is (uuid? redo-history-tx-id))
              (is (not= source-tx-id redo-history-tx-id)))
            (let [source-pending (#'sync-apply/pending-tx-by-id test-repo source-tx-id)
                  pending-after-redo (#'sync-apply/pending-txs test-repo)
                  new-tx-ids (set (map :tx-id pending-after-redo))]
              (is (= 3 (count pending-after-redo)))
              (is (= 3 (count new-tx-ids)))
              (is (contains? new-tx-ids source-tx-id))
              (is (= "hello"
                     (get-in source-pending [:forward-outliner-ops 0 1 0 :block/title])))
              (is (= "child 1"
                     (get-in source-pending [:inverse-outliner-ops 0 1 0 :block/title]))))))))))

(deftest apply-history-action-semantic-op-must-not-fallback-to-raw-tx-test
  (testing "semantic history action should not fallback to raw tx replay"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          tx-id (random-uuid)
          child-uuid (:block/uuid child1)
          before-title (:block/title (d/entity @conn (:db/id child1)))
          missing-uuid (random-uuid)
          raw-title "raw fallback title"
          tx-data [[:db/add [:block/uuid child-uuid] :block/title raw-title]]]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at (.now js/Date)
             :db-sync/outliner-op :save-block
             :db-sync/forward-outliner-ops [[:save-block [{:block/uuid missing-uuid
                                                           :block/title "broken semantic"} {}]]]
             :db-sync/normalized-tx-data tx-data
             :db-sync/reversed-tx-data []}])
          (let [result (#'sync-apply/apply-history-action! test-repo tx-id false {})]
            (is (= false (:applied? result)))
            (is (= :invalid-history-action-ops
                   (:reason result))))
          (is (= before-title
                 (:block/title (d/entity @conn [:block/uuid child-uuid])))))))))

(deftest apply-history-action-inline-semantic-op-rejects-numeric-ref-ids-test
  (testing "inline semantic history action should reject stale numeric ref ids before replay"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          tx-id (random-uuid)
          child-uuid (:block/uuid child1)
          stale-ref-id 99999999]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [result (#'sync-apply/apply-history-action!
                        test-repo
                        tx-id
                        false
                        {:outliner-op :save-block
                         :db-sync/forward-outliner-ops [[:save-block [{:block/uuid child-uuid
                                                                       :block/tags #{stale-ref-id}}
                                                                      {}]]]
                         :db-sync/inverse-outliner-ops [[:save-block [{:block/uuid child-uuid
                                                                       :block/title "child 1"}
                                                                      {}]]]})]
            (is (= false (:applied? result)))
            (is (= :invalid-history-action-ops
                   (:reason result)))))))))

(deftest apply-history-action-redo-invalid-insert-conflict-skips-fail-fast-test
  (testing "redo conflict on stale insert target should return error result without fail-fast logger"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          tx-id (random-uuid)
          missing-parent-uuid (random-uuid)
          inserted-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at (.now js/Date)
             :db-sync/outliner-op :insert-blocks
             :db-sync/forward-outliner-ops [[:insert-blocks [[{:block/uuid inserted-uuid
                                                               :block/title ""
                                                               :block/parent [:block/uuid missing-parent-uuid]}
                                                              [:block/uuid missing-parent-uuid]
                                                              {:sibling? false
                                                               :keep-uuid? true}]]]]
             :db-sync/normalized-tx-data []
             :db-sync/reversed-tx-data []}])
          (with-redefs [sync-util/fail-fast (fn [_tag data]
                                              (throw (ex-info "fail-fast-called" data)))]
            (let [result (#'sync-apply/apply-history-action! test-repo tx-id false {})]
              (is (= false (:applied? result)))
              (is (= :invalid-history-action-ops
                     (:reason result)))
              (is (= :insert-blocks
                     (get-in result [:action :outliner-op]))))))))))

(deftest apply-history-action-save-block-ignores-stale-db-id-when-uuid-exists-test
  (testing "semantic save-block replay should resolve by uuid and ignore stale db/id"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          tx-id (random-uuid)
          child-uuid (:block/uuid child1)
          stale-db-id 99999999
          new-title "semantic replay with stale db id"]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at (.now js/Date)
             :db-sync/outliner-op :save-block
             :db-sync/forward-outliner-ops [[:save-block [{:db/id stale-db-id
                                                           :block/uuid child-uuid
                                                           :block/title new-title}
                                                          {}]]]
             :db-sync/normalized-tx-data []
             :db-sync/reversed-tx-data []}])
          (let [result (#'sync-apply/apply-history-action! test-repo tx-id false {})]
            (is (= true (:applied? result)))
            (is (= new-title
                   (:block/title (d/entity @conn [:block/uuid child-uuid]))))))))))

(deftest reverse-local-txs-uses-reversed-tx-data-test
  (testing "rebase reverse uses reversed tx-data even when semantic inverse ops are missing"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          tx-id (random-uuid)
          child-id (:db/id child1)
          child-uuid (:block/uuid child1)
          local-tx {:tx-id tx-id
                    :outliner-op :save-block
                    :forward-outliner-ops [[:save-block [{:block/uuid (random-uuid)
                                                          :block/title "value"} {}]]]
                    :inverse-outliner-ops nil
                    :reversed-tx [[:db/add child-id :block/title "raw reverse"]]}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [reports (#'sync-apply/reverse-local-txs! conn [local-tx])]
            (is (= 1 (count reports)))
            (is (= "raw reverse"
                   (:block/title (d/entity @conn [:block/uuid child-uuid]))))))))))

(deftest reverse-local-txs-keeps-order-add-for-restored-entity-test
  (testing "reverse should keep :db/add :block/order when restoring a deleted block"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          tx-id (random-uuid)
          restored-id 999999
          restored-uuid (random-uuid)
          now (.now js/Date)
          parent-id (:db/id parent)
          local-tx {:tx-id tx-id
                    :outliner-op :delete-block
                    :reversed-tx [[:db/add restored-id :block/uuid restored-uuid]
                                  [:db/add restored-id :block/title "reverse-restored"]
                                  [:db/add restored-id :block/created-at now]
                                  [:db/add restored-id :block/updated-at now]
                                  [:db/add restored-id :block/page parent-id]
                                  [:db/add restored-id :block/parent parent-id]
                                  [:db/add restored-id :block/order "a0"]]}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (is (nil? (d/entity @conn [:block/uuid restored-uuid])))
          (let [reports (#'sync-apply/reverse-local-txs! conn [local-tx])
                restored (d/entity @conn [:block/uuid restored-uuid])]
            (is (= 1 (count reports)))
            (is (= "reverse-restored" (:block/title restored)))
            (is (= "a0" (:block/order restored)))))))))

(deftest reverse-local-txs-resolves-existing-uuid-string-temp-id-test
  (testing "reverse should resolve uuid-string temp ids to existing entities"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          tx-id (random-uuid)
          child-uuid (:block/uuid child1)
          child-temp-id (str child-uuid)
          local-tx {:tx-id tx-id
                    :outliner-op :delete-blocks
                    :reversed-tx [[:db/add child-temp-id :block/uuid child-uuid 536880744]
                                  [:db/add child-temp-id :block/title "reverse existing" 536880744]]}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [reports (#'sync-apply/reverse-local-txs! conn [local-tx])
                child' (d/entity @conn [:block/uuid child-uuid])]
            (is (= 1 (count reports)))
            (is (= (:db/id child1) (:db/id child')))
            (is (= "reverse existing" (:block/title child')))))))))

(deftest reverse-local-txs-drops-stale-duplicate-block-uuid-reverse-test
  (testing "stale reverse tx-data should not abort when a block uuid is already owned"
    (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
          tx-id (random-uuid)
          stale-uuid (:block/uuid child1)
          duplicate-uuid (:block/uuid child2)
          local-tx {:tx-id tx-id
                    :outliner-op :insert-blocks
                    :forward-outliner-ops [[:insert-blocks [[{:block/uuid stale-uuid
                                                               :block/title "stale forward"}]
                                                             duplicate-uuid
                                                             {:keep-uuid? true}]]]
                    :inverse-outliner-ops []
                    :reversed-tx [[:db/add [:block/uuid stale-uuid]
                                   :block/uuid
                                   duplicate-uuid]]}]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (with-silenced-console-error
            (fn []
              (let [reports (#'sync-apply/reverse-local-txs! conn [local-tx])]
                (is (= [{:tx-id tx-id :status :failed}] reports))
                (is (= stale-uuid
                       (:block/uuid (d/entity @conn (:db/id child1)))))
                (is (= duplicate-uuid
                       (:block/uuid (d/entity @conn (:db/id child2)))))))))))))

(deftest reverse-local-txs-skips-validation-for-rebase-intermediate-state-test
  (testing "reverse tx application should not validate the temporary pre-rebase state"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)
          tx-id (random-uuid)
          child-id (:db/id child1)]
      (d/transact! conn [[:db/add child-id :logseq.property/created-by-ref (:db/id parent)]])
      (with-datascript-conns conn client-ops-conn
        (fn []
          (with-silenced-console-error
            (fn []
              (let [reports (#'sync-apply/reverse-local-txs!
                             conn
                             [{:tx-id tx-id
                               :outliner-op :insert-blocks
                               :reversed-tx [[:db/retract child-id
                                              :block/title
                                              "child 1"]]}])]
                (is (= 1 (count reports)))
                (is (nil? (:block/title (d/entity @conn child-id))))))))))))

(deftest apply-remote-txs-reverses-parent-insert-with-existing-child-without-orphaning-test
  (testing "reversing a queued parent insert should not leave existing children without a parent"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)
          page-uuid (:block/uuid (:block/page parent))
          target-uuid (:block/uuid parent)
          remote-block-id (:db/id child1)
          inserted-parent-uuid (random-uuid)
          inserted-child-uuid (random-uuid)]
      (d/transact!
       conn
       [[:db/add "queued-parent" :block/uuid inserted-parent-uuid]
        [:db/add "queued-parent" :block/title "queued parent"]
        [:db/add "queued-parent" :block/page [:block/uuid page-uuid]]
        [:db/add "queued-parent" :block/parent [:block/uuid target-uuid]]
        [:db/add "queued-parent" :block/order "b1X"]
        [:db/add "queued-parent" :block/created-at 1]
        [:db/add "queued-parent" :block/updated-at 1]
        [:db/add "queued-child" :block/uuid inserted-child-uuid]
        [:db/add "queued-child" :block/title "queued child"]
        [:db/add "queued-child" :block/page [:block/uuid page-uuid]]
        [:db/add "queued-child" :block/parent "queued-parent"]
        [:db/add "queued-child" :block/order "b1Y"]
        [:db/add "queued-child" :block/created-at 1]
        [:db/add "queued-child" :block/updated-at 1]])
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id (random-uuid)
             :db-sync/pending? true
             :db-sync/created-at 1
             :db-sync/outliner-op :insert-blocks
             :db-sync/forward-outliner-ops [[:insert-blocks [[{:block/uuid inserted-parent-uuid
                                                               :block/title "queued parent"}]
                                                             target-uuid
                                                             {:sibling? false
                                                              :keep-uuid? true}]]]
             :db-sync/reversed-tx-data [[:db/retractEntity [:block/uuid inserted-parent-uuid]]]}])
          (let [pending-before (first (#'sync-apply/pending-txs test-repo))]
            (is (= :insert-blocks (:outliner-op pending-before)))
            (is (seq (:forward-outliner-ops pending-before)))
            (is (some #(= [:db/retractEntity [:block/uuid inserted-parent-uuid]] %)
                      (:reversed-tx pending-before))))
          (let [result (try
                         (#'sync-apply/apply-remote-txs!
                          test-repo
                          nil
                          [{:tx-data [[:db/add remote-block-id
                                       :block/title
                                       "remote while nested insert pending"]]}])
                         nil
                         (catch :default error
                           error))]
            (is (nil? result))
            (let [inserted-parent (d/entity @conn [:block/uuid inserted-parent-uuid])
                  inserted-child (d/entity @conn [:block/uuid inserted-child-uuid])
                  validation (db-validate/validate-local-db! @conn)]
              (is (= "queued parent" (:block/title inserted-parent)))
              (when inserted-child
                (is (some? (:block/parent inserted-child)))
                (is (some? (:block/page inserted-child))))
              (is (empty? (non-recycle-validation-entities validation))
                  (str (:errors validation))))))))))

(deftest apply-remote-txs-drops-stale-save-block-reverse-test
  (testing "stale pending save-block reverse should not abort remote apply"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          tx-id (random-uuid)
          missing-uuid (random-uuid)
          parent-uuid (:block/uuid parent)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/outliner-op :save-block
             :db-sync/forward-outliner-ops [[:save-block [{:block/uuid missing-uuid
                                                            :block/title "stale forward"} {}]]]
             :db-sync/inverse-outliner-ops [[:save-block [{:block/uuid missing-uuid
                                                            :block/title "stale reverse"} {}]]]
             :db-sync/normalized-tx-data [[:db/add [:block/uuid missing-uuid] :block/title "stale forward"]]
             :db-sync/reversed-tx-data [[:db/add [:block/uuid missing-uuid] :block/title "stale reverse"]]}])
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/add [:block/uuid parent-uuid] :block/title "remote parent"]])
          (let [row (client-op-tx-row client-ops-conn tx-id)]
            (is (= "remote parent" (:block/title (d/entity @conn [:block/uuid parent-uuid]))))
            (is (= 0 (aget row "pending")))))))))

(deftest enqueue-local-tx-keeps-mixed-semantic-forward-outliner-ops-test
  (testing "mixed semantic outliner ops stay semantic and preserve op ordering"
    (let [{:keys [conn client-ops-conn child2]} (setup-parent-child)
          _ (mark-graph-synced! conn)
          block-id (:db/id child2)
          block-uuid (:block/uuid child2)
          tx-report (d/with @conn
                            [[:db/add block-id :block/title "mixed fallback"]]
                            (assoc local-tx-meta
                                   :outliner-op :save-block
                                   :outliner-ops [[:save-block [{:block/uuid block-uuid
                                                                 :block/title "mixed fallback"} {}]]
                                                  [:indent-outdent-blocks [[block-id]
                                                                           false
                                                                           {:parent-original nil
                                                                            :logical-outdenting? nil}]]]))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (db-sync/enqueue-local-tx! test-repo tx-report)
          (let [{:keys [forward-outliner-ops]} (first (#'sync-apply/pending-txs test-repo))]
            (is (= :save-block (ffirst forward-outliner-ops)))
            (is (= :indent-outdent-blocks (first (second forward-outliner-ops))))
            (is (= [block-uuid]
                   (get-in forward-outliner-ops [1 1 0])))))))))

(deftest apply-history-action-undo-delete-blocks-noops-when-target-missing-test
  (testing "undo delete-blocks should no-op when the target block is already missing"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          tx-id (random-uuid)
          child-uuid (:block/uuid child1)
          missing-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at (.now js/Date)
             :db-sync/outliner-op :delete-blocks
             :db-sync/forward-outliner-ops
             [[:save-block [{:block/uuid child-uuid
                             :block/title "semantic source"} nil]]]
             :db-sync/inverse-outliner-ops
             [[:delete-blocks [[[:block/uuid missing-uuid]] {}]]]
             :db-sync/normalized-tx-data []
             :db-sync/reversed-tx-data []}])
          (is (= true
                 (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
          (is (some? (d/entity @conn [:block/uuid child-uuid]))))))))

(deftest enqueue-local-tx-persists-semantic-undo-ops-test
  (testing "undo local tx persists explicit semantic forward and inverse ops"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          _ (mark-graph-synced! conn)
          tx-id (random-uuid)
          forward-ops [[:save-block [{:block/uuid (:block/uuid child1)
                                      :block/title "undo value"} {}]]]
          inverse-ops [[:save-block [{:block/uuid (:block/uuid child1)
                                      :block/title "child 1"} {}]]]
          tx-report (d/with @conn
                            [[:db/add (:db/id child1) :block/title "undo value"]]
                            (assoc local-tx-meta
                                   :db-sync/tx-id tx-id
                                   :db-sync/forward-outliner-ops forward-ops
                                   :db-sync/inverse-outliner-ops inverse-ops
                                   :outliner-op :save-block
                                   :undo? true
                                   :gen-undo-ops? false))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (db-sync/enqueue-local-tx! test-repo tx-report)
          (let [pending (first (#'sync-apply/pending-txs test-repo))
                raw-pending (client-op/get-local-tx-entry test-repo tx-id)]
            (is (= tx-id (:tx-id pending)))
            (is (= forward-ops (:forward-outliner-ops pending)))
            (is (= forward-ops (:forward-outliner-ops raw-pending)))
            (is (= inverse-ops (:inverse-outliner-ops raw-pending)))))))))

(deftest direct-outliner-page-delete-persists-delete-page-outliner-op-test
  (testing "direct outliner-page/delete! still persists singleton delete-page forward-outliner-ops"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Delete Me"}}]})
          client-ops-conn (new-client-ops-db)
          page (db-test/find-page-by-title @conn "Delete Me")]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-page/delete! conn (:block/uuid page) {})
          (let [{:keys [forward-outliner-ops inverse-outliner-ops]} (first (#'sync-apply/pending-txs test-repo))]
            (is (= :delete-page (ffirst forward-outliner-ops)))
            (is (= (:block/uuid page)
                   (get-in forward-outliner-ops [0 1 0])))
            (is (seq inverse-outliner-ops))))))))

(deftest delete-page-rewrites-node-refs-and-semantic-undo-redo-test
  (testing "moving a page to recycle rewrites node refs and semantic undo/redo restores and reapplies them"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "Delete Me"}}
                                    {:page {:block/title "Ref Page"}
                                     :blocks [{:block/title "seed"}]}]})
          client-ops-conn (new-client-ops-db)
          page (db-test/find-page-by-title @conn "Delete Me")
          page-id (:db/id page)
          page-uuid (:block/uuid page)
          ref-block (db-test/find-block-by-content @conn "seed")
          ref-block-uuid (:block/uuid ref-block)
          node-ref-content (str "ref " (page-ref/->page-ref page-uuid))
          title-content "ref Delete Me"]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (ldb/transact! conn [{:db/id (:db/id ref-block)
                                :block/title node-ref-content
                                :block/refs #{page-id}}])
          (outliner-page/delete! conn page-uuid {})
          (let [{:keys [tx-id forward-outliner-ops inverse-outliner-ops]}
                (->> (#'sync-apply/pending-txs test-repo)
                     (filter #(= :delete-page (:outliner-op %)))
                     last)]
            (is (= :delete-page (ffirst forward-outliner-ops)))
            (is (some (fn [[op [block]]]
                        (and (= :save-block op)
                             (= ref-block-uuid (:block/uuid block))
                             (= title-content (:block/title block))))
                      forward-outliner-ops))
            (is (some (fn [[op [target-page-uuid]]]
                        (and (= :restore-recycled op)
                             (= page-uuid target-page-uuid)))
                      inverse-outliner-ops))
            (is (some (fn [[op [block]]]
                        (and (= :save-block op)
                             (= ref-block-uuid (:block/uuid block))
                             (= node-ref-content (:block/title block))))
                      inverse-outliner-ops))
            (is (= title-content
                   (:block/raw-title (d/entity @conn [:block/uuid ref-block-uuid]))))
            (is (not (contains? (set (map :db/id (:block/refs (d/entity @conn [:block/uuid ref-block-uuid]))))
                                page-id)))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
            (is (= node-ref-content
                   (:block/raw-title (d/entity @conn [:block/uuid ref-block-uuid]))))
            (is (contains? (set (map :db/id (:block/refs (d/entity @conn [:block/uuid ref-block-uuid]))))
                           page-id))
            (is (nil? (:logseq.property/deleted-at (d/entity @conn [:block/uuid page-uuid]))))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id false {}))))
            (is (= title-content
                   (:block/raw-title (d/entity @conn [:block/uuid ref-block-uuid]))))
            (is (not (contains? (set (map :db/id (:block/refs (d/entity @conn [:block/uuid ref-block-uuid]))))
                                page-id)))
            (is (integer? (:logseq.property/deleted-at (d/entity @conn [:block/uuid page-uuid]))))))))))

(deftest direct-outliner-property-set-persists-set-block-property-outliner-op-test
  (testing "direct outliner-property/set-block-property! persists tx without semantic property forward ops"
    (let [graph {:properties {:p2 {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn (db-test/create-conn-with-blocks graph)
          client-ops-conn (new-client-ops-db)
          block (db-test/find-block-by-content @conn "local object")
          property-id :user.property/p2]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-property/set-block-property! conn
                                                 [:block/uuid (:block/uuid block)]
                                                 property-id
                                                 "local value")
          (let [pending (#'sync-apply/pending-txs test-repo)
                property-tx (some (fn [tx]
                                    (when (= :set-block-property (:outliner-op tx))
                                      tx))
                                  pending)]
            (is (seq pending))
            (is (some? property-tx))
            (is (= [] (:forward-outliner-ops property-tx)))))))))

(deftest rebase-replays-direct-set-block-property-without-semantic-ops-test
  (testing "rebase should keep direct set-block-property value when pending tx has no semantic ops"
    (let [graph {:properties {:p2 {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn-a (db-test/create-conn-with-blocks graph)
          conn-b (d/conn-from-db @conn-a)
          client-ops-conn (new-client-ops-db)
          remote-tx (atom nil)]
      (d/listen! conn-b ::capture-rebase-direct-property-set
                 (fn [tx-report]
                   (when-not @remote-tx
                     (reset! remote-tx
                             (db-normalize/normalize-tx-data
                              (:db-after tx-report)
                              (:db-before tx-report)
                              (:tx-data tx-report))))))
      (try
        (with-datascript-conns conn-a client-ops-conn
          (fn []
            (let [local-block (db-test/find-block-by-content @conn-a "local object")
                  block-uuid (:block/uuid local-block)
                  property-id :user.property/p2]
              (outliner-property/set-block-property! conn-a
                                                     [:block/uuid block-uuid]
                                                     property-id
                                                     "local value")
              (let [pending-before (first (#'sync-apply/pending-txs test-repo))
                    tx-id (:tx-id pending-before)]
                (is (some? pending-before))
                (is (= :set-block-property (:outliner-op pending-before)))
                (is (= [] (:forward-outliner-ops pending-before)))
                (outliner-core/save-block! conn-b
                                           {:block/uuid block-uuid
                                            :block/title "remote title"}
                                           {})
                (#'sync-apply/apply-remote-tx! test-repo nil @remote-tx)
                (let [block-after (d/entity @conn-a [:block/uuid block-uuid])
                      property-value (:user.property/p2 block-after)
                      pending-after (#'sync-apply/pending-tx-by-id test-repo tx-id)]
                  (is (= "remote title" (:block/title block-after)))
                  (is (= "local value"
                         (if (map? property-value)
                           (:block/title property-value)
                           property-value)))
                  (is (some? pending-after)))))))
        (finally
          (d/unlisten! conn-b ::capture-rebase-direct-property-set))))))

(deftest canonical-set-block-property-rewrites-ref-values-to-stable-refs-test
  (testing "ref-valued set-block-property no longer persists semantic forward ops"
    (let [graph {:properties {:x7 {:logseq.property/type :page
                                   :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn (db-test/create-conn-with-blocks graph)
          client-ops-conn (new-client-ops-db)
          block (db-test/find-block-by-content @conn "local object")
          property-id :user.property/x7]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-page/create! conn "Page y" {})
          (let [page-y (db-test/find-page-by-title @conn "Page y")]
            (outliner-property/set-block-property! conn
                                                   [:block/uuid (:block/uuid block)]
                                                   property-id
                                                   (:db/id page-y))
            (let [pending (#'sync-apply/pending-txs test-repo)
                  property-tx (some (fn [{:keys [forward-outliner-ops]}]
                                      (when (= :set-block-property (ffirst forward-outliner-ops))
                                        forward-outliner-ops))
                                    pending)]
              (is (nil? property-tx)))))))))

(deftest canonical-batch-set-property-rewrites-ref-values-to-stable-refs-test
  (testing "ref-valued batch-set-property no longer persists semantic forward ops"
    (let [graph {:properties {:x7 {:logseq.property/type :page
                                   :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object 1"}
                            {:block/title "local object 2"}]}]}
          conn (db-test/create-conn-with-blocks graph)
          client-ops-conn (new-client-ops-db)
          block-1 (db-test/find-block-by-content @conn "local object 1")
          block-2 (db-test/find-block-by-content @conn "local object 2")
          property-id :user.property/x7]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-page/create! conn "Page y" {})
          (let [page-y (db-test/find-page-by-title @conn "Page y")]
            (apply-ops! conn
                        [[:batch-set-property [[(:db/id block-1)
                                                (:db/id block-2)]
                                               property-id
                                               (:db/id page-y)
                                               {}]]]
                        {})
            (let [pending (#'sync-apply/pending-txs test-repo)
                  property-tx (some (fn [{:keys [forward-outliner-ops]}]
                                      (when (= :batch-set-property (ffirst forward-outliner-ops))
                                        forward-outliner-ops))
                                    pending)]
              (is (nil? property-tx)))))))))

(deftest apply-history-action-replays-batch-set-property-from-tx-data-with-lookup-refs-test
  (testing "apply-history-action should replay batch-set-property from tx-data when semantic op carries lookup refs"
    (let [graph {:properties {:x7 {:logseq.property/type :page
                                   :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn (db-test/create-conn-with-blocks graph)
          client-ops-conn (new-client-ops-db)
          property-id :user.property/x7]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-page/create! conn "Page y" {})
          (let [block (db-test/find-block-by-content @conn "local object")
                page-y (db-test/find-page-by-title @conn "Page y")
                block-ref [:block/uuid (:block/uuid block)]
                page-y-ref [:block/uuid (:block/uuid page-y)]
                action-tx-id (random-uuid)]
            (seed-client-op-txs!
             test-repo
             [{:db-sync/tx-id action-tx-id
               :db-sync/pending? true
               :db-sync/forward-outliner-ops
               [[:batch-set-property [[block-ref]
                                      property-id
                                      page-y-ref
                                      {:entity-id? true}]]]
               :db-sync/inverse-outliner-ops
               [[:batch-remove-property [[block-ref] property-id]]]
               :db-sync/normalized-tx-data [[:db/add block-ref property-id page-y-ref]]
               :db-sync/reversed-tx-data [[:db/retract block-ref property-id page-y-ref]]}])
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id false {}))))
            (is (= #{"page y"}
                   (set (map :block/name (:user.property/x7 (d/entity @conn block-ref))))))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id true {}))))
            (is (empty? (:user.property/x7 (d/entity @conn block-ref))))))))))

(deftest apply-history-action-replays-batch-set-property-from-tx-data-with-raw-uuid-ids-test
  (testing "apply-history-action should replay batch-set-property from tx-data with raw uuid block ids"
    (let [graph {:properties {:heading {:db/ident :logseq.property/heading
                                        :logseq.property/type :number
                                        :db/cardinality :db.cardinality/one}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn (db-test/create-conn-with-blocks graph)
          client-ops-conn (new-client-ops-db)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [block (db-test/find-block-by-content @conn "local object")
                block-uuid (:block/uuid block)
                block-ref [:block/uuid block-uuid]
                action-tx-id (random-uuid)]
            (seed-client-op-txs!
             test-repo
             [{:db-sync/tx-id action-tx-id
               :db-sync/pending? true
               :db-sync/forward-outliner-ops
               [[:batch-set-property [[block-uuid]
                                      :logseq.property/heading
                                      2
                                      nil]]]
               :db-sync/inverse-outliner-ops
               [[:batch-remove-property [[block-ref] :logseq.property/heading]]]
               :db-sync/normalized-tx-data [[:db/add block-ref :logseq.property/heading 2]]
               :db-sync/reversed-tx-data [[:db/retract block-ref :logseq.property/heading 2]]}])
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id false {}))))
            (is (= 2
                   (:logseq.property/heading (d/entity @conn block-ref))))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id true {}))))
            (is (nil? (:logseq.property/heading (d/entity @conn block-ref))))))))))

(deftest apply-history-action-redo-replays-batch-set-property-with-raw-uuid-ids-test
  (testing "redo should replay batch-set-property from raw tx-data when semantic op stores raw uuid block ids"
    (let [graph {:properties {:heading {:db/ident :logseq.property/heading
                                        :logseq.property/type :number
                                        :db/cardinality :db.cardinality/one}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn (db-test/create-conn-with-blocks graph)
          client-ops-conn (new-client-ops-db)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [block (db-test/find-block-by-content @conn "local object")
                block-uuid (:block/uuid block)
                block-ref [:block/uuid block-uuid]
                action-tx-id (random-uuid)
                tx-data [[:db/add block-ref :logseq.property/heading 2]]
                reversed-tx-data [[:db/retract block-ref :logseq.property/heading 2]]]
            (seed-client-op-txs!
             test-repo
             [{:db-sync/tx-id action-tx-id
               :db-sync/pending? true
               :db-sync/forward-outliner-ops
               [[:batch-set-property [[block-uuid]
                                      :logseq.property/heading
                                      2
                                      nil]]]
               :db-sync/inverse-outliner-ops
               [[:batch-remove-property [[block-ref]
                                         :logseq.property/heading]]]
               :db-sync/normalized-tx-data tx-data
               :db-sync/reversed-tx-data reversed-tx-data}])
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id false {}))))
            (is (= 2
                   (:logseq.property/heading (d/entity @conn block-ref))))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id true {}))))
            (is (nil? (:logseq.property/heading (d/entity @conn block-ref))))))))))

(deftest apply-history-action-replays-set-block-property-from-tx-data-with-lookup-refs-test
  (testing "apply-history-action should replay set-block-property from tx-data when semantic op carries lookup refs"
    (let [graph {:properties {:x7 {:logseq.property/type :page
                                   :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn (db-test/create-conn-with-blocks graph)
          client-ops-conn (new-client-ops-db)
          property-id :user.property/x7]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-page/create! conn "Page y" {})
          (let [block (db-test/find-block-by-content @conn "local object")
                page-y (db-test/find-page-by-title @conn "Page y")
                block-ref [:block/uuid (:block/uuid block)]
                page-y-ref [:block/uuid (:block/uuid page-y)]
                action-tx-id (random-uuid)]
            (seed-client-op-txs!
             test-repo
             [{:db-sync/tx-id action-tx-id
               :db-sync/pending? true
               :db-sync/forward-outliner-ops
               [[:set-block-property [block-ref property-id page-y-ref]]]
               :db-sync/inverse-outliner-ops
               [[:remove-block-property [block-ref property-id]]]
               :db-sync/normalized-tx-data [[:db/add block-ref property-id page-y-ref]]
               :db-sync/reversed-tx-data [[:db/retract block-ref property-id page-y-ref]]}])
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id false {}))))
            (is (= #{"page y"}
                   (set (map :block/name (:user.property/x7 (d/entity @conn block-ref))))))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id true {}))))
            (is (empty? (:user.property/x7 (d/entity @conn block-ref))))))))))

(deftest apply-history-action-skips-sync-fix-pending-tx-test
  (testing "sync maintenance fix txs are not replayed through undo/redo"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          tx-id (random-uuid)
          missing-block-ref [:block/uuid (random-uuid)]]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/outliner-op :fix
             :db-sync/pending? true
             :db-sync/normalized-tx-data [[:db/add missing-block-ref :block/title "missing"]]
             :db-sync/reversed-tx-data [[:db/retract missing-block-ref :block/title "missing"]]}])
          (let [result (#'sync-apply/apply-history-action! test-repo tx-id true {})]
            (is (false? (:applied? result)))
            (is (= :unsupported-history-action (:reason result)))))))))

(deftest replay-recycle-delete-permanently-removes-recycled-page-test
  (testing "replay should permanently delete a recycled page subtree"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page 1"}
                  :blocks [{:block/title "child 1"}]}])
          page (db-test/find-page-by-title @conn "page 1")
          child (db-test/find-block-by-content @conn "child 1")
          page-uuid (:block/uuid page)
          child-uuid (:block/uuid child)]
      (outliner-page/delete! conn page-uuid {})
      (is (true? (ldb/recycled? (d/entity @conn [:block/uuid page-uuid]))))
      (is (some? (#'sync-apply/replay-canonical-outliner-op!
                  conn
                  [:recycle-delete-permanently [[:block/uuid page-uuid]]]
                  nil)))
      (is (nil? (d/entity @conn [:block/uuid page-uuid])))
      (is (nil? (d/entity @conn [:block/uuid child-uuid]))))))

(deftest replay-recycle-delete-permanently-removes-recycled-block-test
  (testing "replay should permanently delete a recycled block subtree"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page 1"}
                  :blocks [{:block/title "parent"
                            :build/children [{:block/title "child"}]}]}])
          parent (db-test/find-block-by-content @conn "parent")
          child (db-test/find-block-by-content @conn "child")
          parent-uuid (:block/uuid parent)
          child-uuid (:block/uuid child)]
      (ldb/transact! conn
                     (outliner-recycle/recycle-blocks-tx-data @conn [parent] {})
                     {:outliner-op :delete-blocks})
      (is (true? (ldb/recycled? (d/entity @conn [:block/uuid parent-uuid]))))
      (is (some? (#'sync-apply/replay-canonical-outliner-op!
                  conn
                  [:recycle-delete-permanently [[:block/uuid parent-uuid]]]
                  nil)))
      (is (nil? (d/entity @conn [:block/uuid parent-uuid])))
      (is (nil? (d/entity @conn [:block/uuid child-uuid]))))))

(deftest replay-recycle-delete-permanently-missing-root-is-idempotent-test
  (testing "replay should no-op when recycled root has already been removed"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page 1"}}])
          missing-uuid (random-uuid)]
      (is (nil? (#'sync-apply/replay-canonical-outliner-op!
                 conn
                 [:recycle-delete-permanently [[:block/uuid missing-uuid]]]
                 nil))))))

(deftest apply-history-action-replays-set-block-property-from-tx-data-with-raw-uuid-id-test
  (testing "apply-history-action should replay set-block-property from tx-data with raw block uuid ids"
    (let [graph {:classes {:tag1 {}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn (db-test/create-conn-with-blocks graph)
          client-ops-conn (new-client-ops-db)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [block (db-test/find-block-by-content @conn "local object")
                block-uuid (:block/uuid block)
                block-ref [:block/uuid block-uuid]
                tag-id (:db/id (d/entity @conn :user.class/tag1))
                tag-uuid (:block/uuid (d/entity @conn tag-id))
                action-tx-id (random-uuid)]
            (seed-client-op-txs!
             test-repo
             [{:db-sync/tx-id action-tx-id
               :db-sync/pending? true
               :db-sync/forward-outliner-ops
               [[:set-block-property [block-uuid
                                      :block/tags
                                      [:block/uuid tag-uuid]]]]
               :db-sync/inverse-outliner-ops
               [[:remove-block-property [block-ref :block/tags]]]
               :db-sync/normalized-tx-data [[:db/add block-ref :block/tags [:block/uuid tag-uuid]]]
               :db-sync/reversed-tx-data [[:db/retract block-ref :block/tags [:block/uuid tag-uuid]]]}])
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id false {}))))
            (is (= #{tag-id}
                   (set (map :db/id (:block/tags (d/entity @conn block-ref))))))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id true {}))))
            (is (empty? (:block/tags (d/entity @conn block-ref))))))))))

(deftest apply-history-action-redo-replays-set-block-tags-with-raw-uuid-id-test
  (testing "redo should replay set-block-property from raw tx-data with raw block uuid ids for tags"
    (let [graph {:classes {:tag1 {}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn (db-test/create-conn-with-blocks graph)
          client-ops-conn (new-client-ops-db)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [block (db-test/find-block-by-content @conn "local object")
                block-uuid (:block/uuid block)
                block-ref [:block/uuid block-uuid]
                tag (d/entity @conn :user.class/tag1)
                tag-uuid (:block/uuid tag)
                action-tx-id (random-uuid)
                tx-data [[:db/add block-ref :block/tags [:block/uuid tag-uuid]]]
                reversed-tx-data [[:db/retract block-ref :block/tags [:block/uuid tag-uuid]]]]
            (seed-client-op-txs!
             test-repo
             [{:db-sync/tx-id action-tx-id
               :db-sync/pending? true
               :db-sync/forward-outliner-ops
               [[:set-block-property [block-uuid
                                      :block/tags
                                      [:block/uuid tag-uuid]]]]
               :db-sync/inverse-outliner-ops
               [[:remove-block-property [block-ref :block/tags]]]
               :db-sync/normalized-tx-data tx-data
               :db-sync/reversed-tx-data reversed-tx-data}])
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id false {}))))
            (is (= #{(:db/id tag)}
                   (set (map :db/id (:block/tags (d/entity @conn block-ref))))))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo action-tx-id true {}))))
            (is (empty? (:block/tags (d/entity @conn block-ref))))))))))

(deftest apply-history-action-redo-replays-insert-blocks-test
  (testing "apply-history-action should redo an inserted block from semantic history"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          requested-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:insert-blocks [[{:block/title "history insert"
                                          :block/uuid requested-uuid}]
                                        (:db/id parent)
                                        {:sibling? false}]]]
                      local-tx-meta)
          (let [pending (first (#'sync-apply/pending-txs test-repo))
                inserted (db-test/find-block-by-content @conn "history insert")
                inserted-uuid (:block/uuid inserted)
                {:keys [tx-id]} pending]
            (is (= inserted-uuid
                   (get-in pending [:forward-outliner-ops 0 1 0 0 :block/uuid])))
            (is (= inserted-uuid
                   (get-in pending [:inverse-outliner-ops 0 1 0 0])))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
            (is (nil? (d/entity @conn [:block/uuid inserted-uuid])))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id false {}))))
            (let [inserted* (d/entity @conn [:block/uuid inserted-uuid])]
              (is (some? inserted*))
              (is (= "history insert" (:block/title inserted*)))
              (is (= (:block/uuid parent)
                     (some-> inserted* :block/parent :block/uuid))))))))))

(deftest apply-history-action-redo-replays-save-block-test
  (testing "apply-history-action should redo an inline block edit from semantic history"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:save-block [{:block/uuid child-uuid
                                      :block/title "child 1 inline edit"} {}]]]
                      local-tx-meta)
          (let [{:keys [tx-id]} (first (#'sync-apply/pending-txs test-repo))]
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
            (is (= "child 1"
                   (:block/title (d/entity @conn [:block/uuid child-uuid]))))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id false {}))))
            (is (= "child 1 inline edit"
                   (:block/title (d/entity @conn [:block/uuid child-uuid]))))))))))

(deftest apply-history-action-redo-rejects-save-block-with-late-created-query-ref-test
  (testing "redo should reject save-block when a referenced query block does not exist yet"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "source"}]}]})
          client-ops-conn (new-client-ops-db)
          tx-id (random-uuid)
          query-block-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [source (db-test/find-block-by-content @conn "source")
                source-uuid (:block/uuid source)
                source-page-uuid (:block/uuid (:block/page source))]
            (is (some? (d/entity @conn [:block/uuid source-uuid])))
            (seed-client-op-txs!
             test-repo
             [{:db-sync/tx-id tx-id
               :db-sync/pending? true
               :db-sync/created-at (.now js/Date)
               :db-sync/outliner-op :save-block
               :db-sync/forward-outliner-ops
               [[:save-block [{:block/uuid source-uuid
                               :logseq.property/query [:block/uuid query-block-uuid]}
                              nil]]
                [:save-block [{:block/uuid query-block-uuid
                               :block/title ""
                               :block/parent [:block/uuid source-page-uuid]
                               :block/page [:block/uuid source-page-uuid]
                               :block/order "a0"}
                              nil]]]
               :db-sync/inverse-outliner-ops
               [[:remove-block-property [source-uuid
                                         :logseq.property/query]]
                [:delete-blocks [[[:block/uuid query-block-uuid]]
                                 {}]]]
               :db-sync/normalized-tx-data []
               :db-sync/reversed-tx-data []}])
            (let [result (#'sync-apply/apply-history-action! test-repo tx-id false {})
                  error (get result :error)]
              (is (= false (:applied? result)))
              (is (= :error (:reason result)))
              (is (nil? error))
              (is (nil? (d/entity @conn [:block/uuid query-block-uuid])))
              (is (nil? (some-> (d/entity @conn [:block/uuid source-uuid])
                                :logseq.property/query))))))))))

(deftest replay-save-block-missing-block-is-invalid-test
  (testing "replay save-block should reject missing block even when parent/page attrs are present"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "seed"}]}]})
          seed (db-test/find-block-by-content @conn "seed")
          page-uuid (:block/uuid (:block/page seed))
          block-uuid (random-uuid)]
      (is (thrown? js/Error
                   (with-silenced-console-error
                     #(#'sync-apply/replay-canonical-outliner-op!
                       conn
                       [:save-block [{:block/uuid block-uuid
                                      :block/title ""
                                      :block/parent [:block/uuid page-uuid]
                                      :block/page [:block/uuid page-uuid]
                                      :block/order "a0"}
                                     nil]]))))
      (is (nil? (d/entity @conn [:block/uuid block-uuid]))))))

(deftest apply-history-action-redo-replays-status-property-test
  (testing "apply-history-action should redo a status property change"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "task"
                             :build/tags [:logseq.class/Task]
                             :build/properties {:status "Todo"}}]}]})
          client-ops-conn (new-client-ops-db)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [task (db-test/find-block-by-content @conn "task")
                task-uuid (:block/uuid task)]
            (outliner-property/set-block-property! conn
                                                   (:db/id task)
                                                   :logseq.property/status
                                                   "Doing")
            (let [{:keys [tx-id]} (first (#'sync-apply/pending-txs test-repo))]
              (is (= true
                     (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
              (is (= :logseq.property/status.todo
                     (some-> (d/entity @conn [:block/uuid task-uuid])
                             :logseq.property/status
                             :db/ident)))
              (is (= true
                     (:applied? (#'sync-apply/apply-history-action! test-repo tx-id false {}))))
              (is (= :logseq.property/status.doing
                     (some-> (d/entity @conn [:block/uuid task-uuid])
                             :logseq.property/status
                             :db/ident))))))))))

(deftest apply-history-action-redo-replays-upsert-property-test
  (testing "apply-history-action should undo/redo creating a new property page"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "seed"}]}]})
          client-ops-conn (new-client-ops-db)
          property-name "custom_prop_x"
          property-page-ids (fn [db]
                              (set (d/q '[:find [?e ...]
                                          :where
                                          [?e :block/tags :logseq.class/Property]]
                                        db)))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [before-ids (property-page-ids @conn)]
            (apply-ops! conn
                        [[:upsert-property [nil
                                            {:logseq.property/type :default}
                                            {:property-name property-name}]]]
                        local-tx-meta)
            (let [after-ids (property-page-ids @conn)
                  created-id (first (seq (set/difference after-ids before-ids)))
                  created-ident (some-> (d/entity @conn created-id) :db/ident)
                  created-uuid (some-> (d/entity @conn created-id) :block/uuid)
                  {:keys [tx-id]} (first (#'sync-apply/pending-txs test-repo))]
              (is (some? created-id))
              (is (keyword? created-ident))
              (is (uuid? created-uuid))
              (is (some? (d/entity @conn created-id)))
              (let [pending (#'sync-apply/pending-tx-by-id test-repo tx-id)]
                (is (= :upsert-property
                       (ffirst (:forward-outliner-ops pending))))
                (is (= created-ident
                       (get-in pending [:forward-outliner-ops 0 1 0])))
                (is (= :delete-page
                       (ffirst (:inverse-outliner-ops pending))))
                (is (= created-uuid
                       (get-in pending [:inverse-outliner-ops 0 1 0]))
                    (pr-str pending)))
              (is (= true
                     (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
              (is (nil? (d/entity @conn created-ident)))
              (is (= true
                     (:applied? (#'sync-apply/apply-history-action! test-repo tx-id false {}))))
              (let [restored (d/entity @conn created-ident)]
                (is (some? restored))
                (is (= created-uuid (:block/uuid restored)))))))))))

(deftest undo-upsert-property-many-node-restores-previous-schema-test
  (testing "undoing upsert-property schema update should restore previous schema instead of deleting property"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:p-many {:logseq.property/type :node}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "seed"}]}]})
          client-ops-conn (new-client-ops-db)
          property-id :user.property/p-many
          prev-apply-action @undo-redo/*apply-history-action!]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! undo-redo/*apply-history-action! sync-apply/apply-history-action!)
          (try
            (d/transact! conn [[:db/add property-id :logseq.property/classes :logseq.class/Root]])
            (apply-ops! conn
                        [[:upsert-property [property-id
                                            {:logseq.property/type :node
                                             :db/cardinality :many}
                                            {}]]]
                        local-tx-meta)
            (let [{:keys [inverse-outliner-ops]} (last (#'sync-apply/pending-txs test-repo))]
              (is (= :upsert-property
                     (ffirst inverse-outliner-ops)))
              (is (= property-id
                     (get-in inverse-outliner-ops [0 1 0])))
              (is (string? (sqlite-util/write-transit-str inverse-outliner-ops)))
              (is (= :db.cardinality/many
                     (:db/cardinality (d/entity @conn property-id))))
              (let [undo-result (undo-redo/undo test-repo)]
                (is (= true (:undo? undo-result)))
                (is (some? (d/entity @conn property-id)))
                (is (= :db.cardinality/one
                       (:db/cardinality (d/entity @conn property-id))))))
            (finally
              (reset! undo-redo/*apply-history-action! prev-apply-action))))))))

(deftest apply-history-action-redo-replays-block-concat-test
  (testing "block concat history should undo via reversed tx and redo cleanly"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "hellohello"}
                            {:block/title "hello"}]}]})
          client-ops-conn (new-client-ops-db)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [left (db-test/find-block-by-content @conn "hellohello")
                right (db-test/find-block-by-content @conn "hello")
                left-uuid (:block/uuid left)
                right-uuid (:block/uuid right)]
            (apply-ops! conn
                        [[:delete-blocks [[(:db/id right)]
                                          {:deleted-by-uuid (random-uuid)}]]
                         [:save-block [{:block/uuid left-uuid
                                        :block/title "hellohellohello"} nil]]]
                        local-tx-meta)
            (let [{:keys [tx-id]} (first (#'sync-apply/pending-txs test-repo))]
              (is (= "hellohellohello"
                     (:block/title (d/entity @conn [:block/uuid left-uuid]))))
              (is (nil? (d/entity @conn [:block/uuid right-uuid])))
              (is (= true
                     (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
              (is (= "hellohello"
                     (:block/title (d/entity @conn [:block/uuid left-uuid]))))
              (is (some? (d/entity @conn [:block/uuid right-uuid])))
              (is (= true
                     (:applied? (#'sync-apply/apply-history-action! test-repo tx-id false {}))))
              (is (= "hellohellohello"
                     (:block/title (d/entity @conn [:block/uuid left-uuid]))))
              (is (nil? (d/entity @conn [:block/uuid right-uuid]))))))))))

(deftest apply-history-action-redo-replays-save-then-insert-test
  (testing "apply-history-action should redo a combined save-block then insert-block history action"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)
          child-id (:db/id child1)
          inserted-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:save-block [{:block/uuid child-uuid
                                      :block/title "child 1 edited"} {}]]
                       [:insert-blocks [[{:block/title "inserted after save"
                                          :block/uuid inserted-uuid}]
                                        child-id
                                        {:sibling? true}]]]
                      local-tx-meta)
          (let [{:keys [tx-id]} (first (#'sync-apply/pending-txs test-repo))
                inserted-id (d/q '[:find ?e .
                                   :in $ ?title
                                   :where
                                   [?e :block/title ?title]]
                                 @conn
                                 "inserted after save")
                inserted (d/entity @conn inserted-id)
                inserted-uuid' (:block/uuid inserted)]
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
            (is (= "child 1"
                   (:block/title (d/entity @conn [:block/uuid child-uuid]))))
            (is (nil? (d/entity @conn [:block/uuid inserted-uuid'])))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id false {}))))
            (is (= "child 1 edited"
                   (:block/title (d/entity @conn [:block/uuid child-uuid]))))
            (is (= "inserted after save"
                   (:block/title (d/entity @conn [:block/uuid inserted-uuid']))))))))))

(deftest apply-history-action-redo-replays-paste-into-empty-target-test
  (testing "redo should replay paste into an empty target block without invalid rebase op"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "first"}
                            {:block/title ""}]}]})
          client-ops-conn (new-client-ops-db)
          empty-target (db-test/find-block-by-content @conn "")
          empty-target-uuid (:block/uuid empty-target)
          parent-uuid (random-uuid)
          copied-blocks [{:block/uuid parent-uuid
                          :block/title "paste parent"}
                         {:block/uuid (random-uuid)
                          :block/title "paste child"
                          :block/parent [:block/uuid parent-uuid]}]]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:insert-blocks [copied-blocks
                                        (:db/id empty-target)
                                        {:sibling? true
                                         :outliner-op :paste
                                         :replace-empty-target? true}]]]
                      local-tx-meta)
          (let [pending (first (#'sync-apply/pending-txs test-repo))
                {:keys [tx-id]} pending
                pasted-id (d/q '[:find ?e .
                                 :in $ ?title
                                 :where
                                 [?e :block/title ?title]]
                               @conn
                               "paste parent")
                pasted-child-id (d/q '[:find ?e .
                                       :in $ ?title
                                       :where
                                       [?e :block/title ?title]]
                                     @conn
                                     "paste child")
                pasted (d/entity @conn pasted-id)
                pasted-uuid (:block/uuid pasted)
                pasted-child-uuid (:block/uuid (d/entity @conn pasted-child-id))]
            (is (some #(and (= :delete-blocks (first %))
                            (= [empty-target-uuid]
                               (vec (get-in % [1 0]))))
                      (:inverse-outliner-ops pending)))
            (is (some #(and (= :insert-blocks (first %))
                            (= empty-target-uuid
                               (get-in % [1 0 0 :block/uuid])))
                      (:inverse-outliner-ops pending)))
            (is (not-any? #(= :save-block (first %))
                          (:inverse-outliner-ops pending)))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
            (let [restored-target (d/entity @conn [:block/uuid empty-target-uuid])]
              (is (some? restored-target))
              (is (= "" (:block/title restored-target))))
            (is (nil? (d/entity @conn [:block/uuid pasted-child-uuid])))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id false {}))))
            (let [redone (d/entity @conn [:block/uuid pasted-uuid])]
              (is (some? redone))
              (is (= "paste parent" (:block/title redone))))))))))

(deftest apply-history-action-redo-replays-insert-save-delete-sequence-test
  (testing "history actions replay insert -> save -> recycle-delete in undo/redo order"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          inserted-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:insert-blocks [[{:block/title "draft"
                                          :block/uuid inserted-uuid}]
                                        (:db/id parent)
                                        {:sibling? false}]]]
                      local-tx-meta)
          (let [inserted (db-test/find-block-by-content @conn "draft")
                inserted-uuid' (:block/uuid inserted)]
            (apply-ops! conn
                        [[:save-block [{:block/uuid inserted-uuid'
                                        :block/title "published"} {}]]]
                        local-tx-meta)
            (outliner-core/delete-blocks! conn
                                          [(d/entity @conn [:block/uuid inserted-uuid'])]
                                          {})
            (let [pending (#'sync-apply/pending-txs test-repo)
                  insert-action (some #(when (= :insert-blocks (:outliner-op %)) %) pending)
                  save-action (some #(when (= :save-block (:outliner-op %)) %) pending)
                  delete-action (some #(when (= :delete-blocks (:outliner-op %)) %) pending)]
              (is (some? insert-action))
              (is (some? save-action))
              (is (some? delete-action))
              (is (nil? (d/entity @conn [:block/uuid inserted-uuid'])))

              (is (= true
                     (:applied? (#'sync-apply/apply-history-action! test-repo
                                                                    (:tx-id delete-action)
                                                                    true
                                                                    {}))))
              (is (= "published"
                     (:block/title (d/entity @conn [:block/uuid inserted-uuid']))))

              (is (= true
                     (:applied? (#'sync-apply/apply-history-action! test-repo
                                                                    (:tx-id save-action)
                                                                    true
                                                                    {}))))
              (is (= "draft"
                     (:block/title (d/entity @conn [:block/uuid inserted-uuid']))))

              (is (= true
                     (:applied? (#'sync-apply/apply-history-action! test-repo
                                                                    (:tx-id save-action)
                                                                    false
                                                                    {}))))
              (is (= "published"
                     (:block/title (d/entity @conn [:block/uuid inserted-uuid']))))

              (is (= true
                     (:applied? (#'sync-apply/apply-history-action! test-repo
                                                                    (:tx-id delete-action)
                                                                    false
                                                                    {}))))
              (is (nil? (d/entity @conn [:block/uuid inserted-uuid']))))))))))

(deftest apply-history-action-undo-keeps-working-after-remote-non-structural-update-test
  (testing "undo/redo of local semantic save still works after a remote metadata-only update"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          child-id (:db/id child1)
          child-uuid (:block/uuid child1)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:save-block [{:block/uuid child-uuid
                                      :block/title "local-2"} {}]]]
                      local-tx-meta)
          (let [{:keys [tx-id]} (first (#'sync-apply/pending-txs test-repo))]
            (#'sync-apply/apply-remote-tx!
             test-repo
             nil
             [[:db/add child-id :block/updated-at 12345]])
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
            (is (= "child 1"
                   (:block/title (d/entity @conn [:block/uuid child-uuid]))))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo tx-id false {}))))
            (is (= "local-2"
                   (:block/title (d/entity @conn [:block/uuid child-uuid]))))))))))

(deftest apply-history-action-undo-restores-hard-deleted-block-via-semantic-inverse-test
  (testing "history action undo restores a hard-deleted block via semantic inverse ops"
    (let [{:keys [conn client-ops-conn child1 parent]} (setup-parent-child)
          child-uuid (:block/uuid child1)
          parent-uuid (some-> child1 :block/parent :block/uuid)
          page-uuid (some-> parent :block/page :block/uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [_ (outliner-core/delete-blocks! conn
                                                [(d/entity @conn [:block/uuid child-uuid])]
                                                {})
                delete-action (->> (#'sync-apply/pending-txs test-repo)
                                   (filter #(= :delete-blocks (:outliner-op %)))
                                   last)
                deleted (d/entity @conn [:block/uuid child-uuid])]
            (is (some? delete-action))
            (is (nil? deleted))
            (is (= :insert-blocks
                   (ffirst (:inverse-outliner-ops delete-action))))

            (let [undo-result (#'sync-apply/apply-history-action! test-repo
                                                                  (:tx-id delete-action)
                                                                  true
                                                                  {})]
              (is (= true (:applied? undo-result))))
            (let [restored (d/entity @conn [:block/uuid child-uuid])]
              (is (= page-uuid (some-> restored :block/page :block/uuid)))
              (is (= parent-uuid (some-> restored :block/parent :block/uuid)))
              (is (nil? (:logseq.property/deleted-at restored))))))))))

(deftest apply-history-action-undo-restores-multi-parent-delete-via-semantic-inverse-test
  (testing "history action undo restores deleted roots to their original parents when roots span multiple parents"
    (let [{:keys [conn client-ops-conn parent-a parent-b a-child-1 b-child-1]} (setup-two-parents)
          a-child-uuid (:block/uuid a-child-1)
          b-child-uuid (:block/uuid b-child-1)
          parent-a-uuid (:block/uuid parent-a)
          parent-b-uuid (:block/uuid parent-b)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-core/delete-blocks! conn
                                        [(d/entity @conn [:block/uuid a-child-uuid])
                                         (d/entity @conn [:block/uuid b-child-uuid])]
                                        {})
          (let [delete-action (->> (#'sync-apply/pending-txs test-repo)
                                   (filter #(= :delete-blocks (:outliner-op %)))
                                   last)]
            (is (some? delete-action))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo
                                                                  (:tx-id delete-action)
                                                                  true
                                                                  {}))))
            (let [restored-a (d/entity @conn [:block/uuid a-child-uuid])
                  restored-b (d/entity @conn [:block/uuid b-child-uuid])]
              (is (= parent-a-uuid (some-> restored-a :block/parent :block/uuid)))
              (is (= parent-b-uuid (some-> restored-b :block/parent :block/uuid))))))))))

(deftest move-blocks-multi-parent-builds-per-root-inverse-history-test
  (testing "move-blocks across different source parents builds per-root inverse move ops"
    (let [{:keys [conn client-ops-conn parent-b a-child-1 b-child-1 parent-a]} (setup-two-parents)
          a-child-uuid (:block/uuid a-child-1)
          b-child-uuid (:block/uuid b-child-1)
          parent-a-uuid (:block/uuid parent-a)
          parent-b-uuid (:block/uuid parent-b)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:move-blocks [[(:db/id a-child-1)
                                       (:db/id b-child-1)]
                                      (:db/id parent-b)
                                      {:sibling? false}]]]
                      local-tx-meta)
          (let [move-action (->> (#'sync-apply/pending-txs test-repo)
                                 (filter #(= :move-blocks (:outliner-op %)))
                                 last)
                inverse-ops (:inverse-outliner-ops move-action)]
            (is (some? move-action))
            (is (= 2 (count inverse-ops)))
            (is (some #(and (= :move-blocks (first %))
                            (= [a-child-uuid] (get-in % [1 0]))
                            (= parent-a-uuid (get-in % [1 1]))
                            (= false (get-in % [1 2 :sibling?])))
                      inverse-ops))
            (is (some #(and (= :move-blocks (first %))
                            (= [b-child-uuid] (get-in % [1 0]))
                            (= parent-b-uuid (get-in % [1 1]))
                            (= false (get-in % [1 2 :sibling?])))
                      inverse-ops))))))))

(deftest apply-history-action-undo-restores-multi-parent-move-via-semantic-inverse-test
  (testing "history action undo restores moved roots to original parents when roots span multiple parents"
    (let [{:keys [conn client-ops-conn parent-b a-child-1 b-child-1 parent-a]} (setup-two-parents)
          a-child-uuid (:block/uuid a-child-1)
          b-child-uuid (:block/uuid b-child-1)
          parent-a-uuid (:block/uuid parent-a)
          parent-b-uuid (:block/uuid parent-b)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:move-blocks [[(:db/id a-child-1)
                                       (:db/id b-child-1)]
                                      (:db/id parent-b)
                                      {:sibling? false}]]]
                      local-tx-meta)
          (let [move-action (->> (#'sync-apply/pending-txs test-repo)
                                 (filter #(= :move-blocks (:outliner-op %)))
                                 last)]
            (is (some? move-action))
            (is (= true
                   (:applied? (#'sync-apply/apply-history-action! test-repo
                                                                  (:tx-id move-action)
                                                                  true
                                                                  {}))))
            (let [restored-a (d/entity @conn [:block/uuid a-child-uuid])
                  restored-b (d/entity @conn [:block/uuid b-child-uuid])]
              (is (= parent-a-uuid (some-> restored-a :block/parent :block/uuid)))
              (is (= parent-b-uuid (some-> restored-b :block/parent :block/uuid))))))))))

(deftest apply-history-action-undo-replays-move-blocks-with-nested-lookup-ref-id-test
  (testing "undo should replay move-blocks when ids contain a nested lookup-ref wrapper"
    (let [{:keys [conn client-ops-conn parent-b a-child-1]} (setup-two-parents)
          tx-id (random-uuid)
          child-uuid (:block/uuid a-child-1)
          target-parent-uuid (:block/uuid parent-b)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at (.now js/Date)
             :db-sync/outliner-op :move-blocks
             :db-sync/forward-outliner-ops
             [[:save-block [{:block/uuid child-uuid
                             :block/title "semantic source"} nil]]]
             :db-sync/inverse-outliner-ops
             [[:move-blocks [[[:block/uuid child-uuid]]
                             [:block/uuid target-parent-uuid]
                             {:sibling? false}]]]
             :db-sync/normalized-tx-data []
             :db-sync/reversed-tx-data []}])
          (is (= true
                 (:applied? (#'sync-apply/apply-history-action! test-repo tx-id true {}))))
          (is (= target-parent-uuid
                 (some-> (d/entity @conn [:block/uuid child-uuid])
                         :block/parent
                         :block/uuid))))))))

(deftest direct-outliner-core-insert-blocks-persists-insert-blocks-outliner-op-test
  (testing "direct outliner-core/insert-blocks! still persists singleton insert-blocks forward-outliner-ops"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-core/insert-blocks! conn
                                        [{:block/title "direct insert"}]
                                        parent
                                        {:sibling? false})
          (let [{:keys [forward-outliner-ops]} (first (#'sync-apply/pending-txs test-repo))]
            (is (= :insert-blocks (ffirst forward-outliner-ops)))
            (is (= (:block/uuid parent)
                   (get-in forward-outliner-ops [0 1 1])))))))))

(deftest rebase-create-page-keeps-page-uuid-test
  (testing "rebased create-page should preserve the original page uuid"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          page-title "rebase page uuid"]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:create-page [page-title {:redirect? false
                                                  :split-namespace? true
                                                  :tags ()}]]]
                      local-tx-meta)
          (let [page-before (db-test/find-page-by-title @conn page-title)
                page-uuid (:block/uuid page-before)
                pending-before (last (#'sync-apply/pending-txs test-repo))]
            (is (= :create-page (ffirst (:forward-outliner-ops pending-before))))
            (is (= page-uuid (get-in pending-before [:forward-outliner-ops 0 1 1 :uuid])))
            (is (= :delete-page
                   (ffirst (:inverse-outliner-ops pending-before))))
            (is (= page-uuid
                   (get-in pending-before [:inverse-outliner-ops 0 1 0])))
            (#'sync-apply/apply-remote-tx!
             test-repo
             nil
             [[:db/add (:db/id parent) :block/title "parent remote create-page"]])
            (let [page-after (db-test/find-page-by-title @conn page-title)]
              (is (some? page-after))
              (is (= page-uuid (:block/uuid page-after))))))))))

(deftest rebase-duplicate-create-page-keeps-remote-children-test
  (testing "rebased duplicate create-page should not remove remote children"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          page-title "shared rebase page"
          child-uuid (random-uuid)
          now 1760000000000]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:create-page [page-title {:redirect? false
                                                  :split-namespace? true
                                                  :tags ()}]]]
                      local-tx-meta)
          (let [page-uuid (:block/uuid (db-test/find-page-by-title @conn page-title))
                pending-before (last (#'sync-apply/pending-txs test-repo))
                remote-page-tx (:tx pending-before)
                remote-child-tx [[:db/add (str child-uuid) :block/uuid child-uuid]
                                 [:db/add (str child-uuid) :block/title "remote child"]
                                 [:db/add (str child-uuid) :block/page [:block/uuid page-uuid]]
                                 [:db/add (str child-uuid) :block/parent [:block/uuid page-uuid]]
                                 [:db/add (str child-uuid) :block/order "a0"]
                                 [:db/add (str child-uuid) :block/created-at now]
                                 [:db/add (str child-uuid) :block/updated-at now]]]
            (#'sync-apply/apply-remote-txs!
             test-repo
             nil
             [{:tx-data remote-page-tx}
              {:tx-data remote-child-tx}])
            (let [page-after (db-test/find-page-by-title @conn page-title)
                  child-after (d/entity @conn [:block/uuid child-uuid])]
              (is (some? page-after))
              (is (= page-uuid (:block/uuid page-after)))
              (is (= "remote child" (:block/title child-after)))
              (is (= page-uuid (:block/uuid (:block/page child-after)))))))))))

(deftest rebase-drops-stale-title-add-for-remotely-deleted-reference-view-test
  (testing "remote datom batches should not leave a deleted reference view as title-only invalid data"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          page (:block/page parent)
          page-uuid (:block/uuid page)
          page-id (:db/id page)
          local-page-title "Jul 7th, 2026"
          local-page-name (common-util/page-name-sanity-lc local-page-title)
          local-page-uuid (random-uuid)
          view-uuid (random-uuid)
          now 1760000000000
          local-page-tx-data [[:db/add "local-page" :block/name local-page-name]
                              [:db/add "local-page" :block/title local-page-title]
                              [:db/add "local-page" :block/uuid local-page-uuid]
                              [:db/add "local-page" :block/created-at now]
                              [:db/add "local-page" :block/updated-at now]
                              [:db/add "local-page" :block/tags :logseq.class/Page]]
          local-page-reversed-tx-data [[:db/retractEntity [:block/uuid local-page-uuid]]]
          view-tx-data [[:db/add "remote-view" :block/title "Unlinked references"]
                        [:db/add "remote-view" :block/uuid view-uuid]
                        [:db/add "remote-view" :block/created-at now]
                        [:db/add "remote-view" :block/updated-at now]
                        [:db/add "remote-view" :block/page [:block/uuid page-uuid]]
                        [:db/add "remote-view" :block/parent [:block/uuid page-uuid]]
                        [:db/add "remote-view" :block/order "cD66"]
                        [:db/add "remote-view" :logseq.property/view-for [:block/uuid page-uuid]]
                        [:db/add "remote-view" :logseq.property.view/feature-type :unlinked-references]
                        [:db/add "remote-view" :logseq.property.view/group-by-property :block/page]
                        [:db/add "remote-view" :logseq.property.view/type :logseq.property.view/type.list]]]
      (d/transact! conn (concat local-page-tx-data view-tx-data))
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [view (d/entity @conn [:block/uuid view-uuid])
                view-id (:db/id view)
                view-type-id (:db/id (:logseq.property.view/type view))
                group-by-property-id (:db/id (:logseq.property.view/group-by-property view))]
            (seed-client-op-txs!
             test-repo
             [{:db-sync/tx-id (random-uuid)
               :db-sync/pending? true
               :db-sync/created-at now
               :db-sync/outliner-op :create-page
               :db-sync/forward-outliner-ops
               [[:create-page [local-page-title {:redirect? false
                                                 :split-namespace? false
                                                 :today-journal? true
                                                 :tags ()
                                                 :uuid local-page-uuid}]]]
               :db-sync/inverse-outliner-ops [[:delete-page [local-page-uuid {}]]]
               :db-sync/normalized-tx-data local-page-tx-data
               :db-sync/reversed-tx-data local-page-reversed-tx-data}])
            (is (= 1 (count (#'sync-apply/pending-txs test-repo))))
            (#'sync-apply/apply-remote-txs!
             test-repo
             nil
             [{:tx-data [(d/datom view-id :block/created-at now now false)
                         (d/datom view-id :block/order "cD66" now false)
                         (d/datom view-id :block/page page-id now false)
                         (d/datom view-id :block/parent page-id now false)
                         (d/datom view-id :block/title "Unlinked references" now false)
                         (d/datom view-id :block/updated-at now now false)
                         (d/datom view-id :block/uuid view-uuid now false)
                         (d/datom view-id :logseq.property/view-for page-id now false)
                         (d/datom view-id :logseq.property.view/feature-type :unlinked-references now false)
                         (d/datom view-id :logseq.property.view/group-by-property group-by-property-id now false)
                         (d/datom view-id :logseq.property.view/type view-type-id now false)
                         (d/datom view-id :block/title "Unlinked references" (inc now) true)]}])
            (let [view-after (d/entity @conn [:block/uuid view-uuid])
                  validation (db-validate/validate-local-db! @conn)]
              (is (nil? view-after))
              (is (empty? (non-recycle-validation-entities validation))
                  (str (:errors validation))))))))))

(deftest rebase-insert-blocks-keeps-block-uuid-test
  (testing "rebased insert-blocks should preserve the original block uuid"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:insert-blocks [[{:block/title "rebase uuid block"
                                          :block/uuid (random-uuid)}]
                                        (:db/id parent)
                                        {:sibling? false}]]]
                      local-tx-meta)
          (let [block-before (db-test/find-block-by-content @conn "rebase uuid block")
                block-uuid (:block/uuid block-before)
                pending-before (last (#'sync-apply/pending-txs test-repo))]
            (is (some? block-before))
            (is (= :insert-blocks (ffirst (:forward-outliner-ops pending-before))))
            (is (= block-uuid
                   (get-in pending-before [:forward-outliner-ops 0 1 0 0 :block/uuid])))
            (is (= true (get-in pending-before [:forward-outliner-ops 0 1 2 :keep-uuid?])))
            (#'sync-apply/apply-remote-tx!
             test-repo
             nil
             [[:db/add (:db/id parent) :block/title "parent remote insert-blocks"]])
            (let [block-after (d/entity @conn [:block/uuid block-uuid])]
              (is (some? block-after))
              (is (= block-uuid (:block/uuid block-after))))))))))

(deftest rebase-insert-preserves-explicit-creator-test
  (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
        [_ bot-uuid] (outliner-page/create! conn "review-bot" {})
        reply-uuid (random-uuid)
        creator-uuid #(some-> (d/entity @conn [:block/uuid reply-uuid])
                              :logseq.property/created-by-ref :block/uuid)]
    (with-datascript-conns conn client-ops-conn
      (fn []
        (outliner-input/apply-ops!
         conn
         [[:logseq.outliner/insert-blocks-input
           [[{:block/uuid reply-uuid
              :block/title "Bot reply"
              :logseq.property/created-by-ref (d/entid @conn [:block/uuid bot-uuid])}]
            (:block/uuid parent)
            {:keep-uuid? true}]]]
         local-tx-meta)
        (is (= bot-uuid (creator-uuid)) "The initial write uses the bot page.")
        (#'sync-apply/apply-remote-tx!
         test-repo nil [[:db/add (:db/id parent) :block/title "Updated request"]])
        (is (= bot-uuid (creator-uuid)) "A pending reply keeps its author after sync rebase.")))))

(deftest rebase-local-insert-then-save-keeps-cardinality-one-values-test
  (testing "rebasing local insert followed by save should not leave duplicate cardinality-one attrs"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)
          block-id (:db/id child1)
          block-uuid (:block/uuid child1)
          parent-uuid (:block/uuid parent)
          now (.now js/Date)]
      (d/transact! conn [[:db/add block-id :block/title "local saved"]])
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id (random-uuid)
             :db-sync/pending? true
             :db-sync/created-at now
             :db-sync/outliner-op :insert-blocks
             :db-sync/forward-outliner-ops
             [[:insert-blocks [[{:block/title "local inserted"
                                 :block/uuid block-uuid}]
                               parent-uuid
                               {:sibling? false
                                :keep-uuid? true}]]]
             :db-sync/inverse-outliner-ops []
             :db-sync/normalized-tx-data
             [[:db/add [:block/uuid block-uuid] :block/title "local inserted"]]
             :db-sync/reversed-tx-data
             [[:db/retractEntity [:block/uuid block-uuid]]]}
            {:db-sync/tx-id (random-uuid)
             :db-sync/pending? true
             :db-sync/created-at (inc now)
             :db-sync/outliner-op :save-block
             :db-sync/forward-outliner-ops
             [[:save-block [{:block/uuid block-uuid
                             :block/title "local saved"} nil]]]
             :db-sync/inverse-outliner-ops []
             :db-sync/normalized-tx-data
             [[:db/add [:block/uuid block-uuid] :block/title "local saved"]]
             :db-sync/reversed-tx-data
             [[:db/retract [:block/uuid block-uuid] :block/title "local saved"]
              [:db/add [:block/uuid block-uuid] :block/title "local inserted"]]}])
          (is (= 2 (count (#'sync-apply/pending-txs test-repo))))
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/add (:db/id parent) :block/updated-at 1710000000000]])
          (let [block-after (d/entity @conn [:block/uuid block-uuid])
                validation (db-validate/validate-local-db! @conn)]
            (is (= "local saved" (:block/title block-after)))
            (is (empty? (:errors validation))
                (str (:errors validation)))))))))

(deftest rebase-insert-indent-save-sequence-keeps-structural-state-test
  (testing "rebasing insert -> indent -> save follows a parent moved to a different page"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "parent"
                             :build/children [{:block/title "child 1"}]}]}
                  {:page {:block/title "page 2"}
                   :blocks []}]})
          client-ops-conn (new-client-ops-db)
          parent (db-test/find-block-by-content @conn "parent")
          page-1 (db-test/find-page-by-title @conn "page 1")
          page-2 (db-test/find-page-by-title @conn "page 2")
          parent-uuid (:block/uuid parent)
          block-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-core/insert-blocks! conn
                                        [{:block/uuid block-uuid
                                          :block/title ""}]
                                        parent
                                        {:sibling? true
                                         :keep-uuid? true})
          (let [inserted (d/entity @conn [:block/uuid block-uuid])]
            (outliner-core/indent-outdent-blocks! conn [inserted] true)
            (outliner-core/save-block! conn
                                       (assoc (d/entity @conn [:block/uuid block-uuid])
                                              :block/title "121")
                                       {}))
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/retract [:block/uuid parent-uuid] :block/parent [:block/uuid (:block/uuid page-1)]]
            [:db/add [:block/uuid parent-uuid] :block/parent [:block/uuid (:block/uuid page-2)]]
            [:db/retract [:block/uuid parent-uuid] :block/page [:block/uuid (:block/uuid page-1)]]
            [:db/add [:block/uuid parent-uuid] :block/page [:block/uuid (:block/uuid page-2)]]
            [:db/retract [:block/uuid parent-uuid] :block/order (:block/order parent)]
            [:db/add [:block/uuid parent-uuid] :block/order "a0"]])
          (let [block-after (d/entity @conn [:block/uuid block-uuid])]
            (is (some? block-after))
            (is (= "121" (:block/title block-after)))
            (is (= parent-uuid (-> block-after :block/parent :block/uuid)))
            (is (= (:block/uuid page-2) (-> block-after :block/page :block/uuid)))))))))

(deftest rebase-keeps-local-insert-and-save-when-sibling-target-deleted-test
  (testing "local insert followed by save should survive when remote deletes only the sibling insert target"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)
          remote-delete-sibling-tx (:tx-data (outliner-core/delete-blocks @conn [child1] {}))
          block-uuid (random-uuid)]
      (with-redefs [db-sync/enqueue-local-tx!
                    (let [orig db-sync/enqueue-local-tx!]
                      (fn [repo tx-report]
                        (when-not (:rtc-tx? (:tx-meta tx-report))
                          (orig repo tx-report))))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (outliner-core/insert-blocks! conn
                                          [{:block/uuid block-uuid
                                            :block/title ""}]
                                          child1
                                          {:sibling? true
                                           :keep-uuid? true})
            (outliner-core/save-block! conn
                                       (assoc (d/entity @conn [:block/uuid block-uuid])
                                              :block/title "local unsynced text")
                                       {})
            (let [pending-before (#'sync-apply/pending-txs test-repo)]
              (is (<= 2 (count pending-before)))
              (#'sync-apply/apply-remote-tx! test-repo nil remote-delete-sibling-tx)
              (let [block-after (d/entity @conn [:block/uuid block-uuid])
                    parent-after (d/entity @conn [:block/uuid (:block/uuid parent)])]
                (is (some? block-after))
                (is (= "local unsynced text" (:block/title block-after)))
                (is (= (:block/uuid parent-after)
                       (-> block-after :block/parent :block/uuid)))))))))))

(deftest rebase-replays-pending-insert-before-save-when-local-db-missed-pending-block-test
  (testing "stale local DB plus durable pending insert/save should recover the unsynced block during rebase"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          parent-uuid (:block/uuid parent)
          page-uuid (:block/uuid (:block/page parent))
          block-uuid (random-uuid)
          insert-tx-id (random-uuid)
          save-tx-id (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id insert-tx-id
             :db-sync/created-at 1
             :db-sync/outliner-op :insert-blocks
             :db-sync/forward-outliner-ops [[:insert-blocks [[{:block/uuid block-uuid
                                                                :block/title ""}]
                                                              parent-uuid
                                                              {:sibling? false
                                                               :keep-uuid? true}]]]
             :db-sync/inverse-outliner-ops [[:delete-blocks [[block-uuid] {}]]]
             :db-sync/normalized-tx-data [[:db/add (str block-uuid) :block/uuid block-uuid]
                                          [:db/add (str block-uuid) :block/title ""]
                                          [:db/add (str block-uuid) :block/parent [:block/uuid parent-uuid]]
                                          [:db/add (str block-uuid) :block/page [:block/uuid page-uuid]]
                                          [:db/add (str block-uuid) :block/order "a0"]]
             :db-sync/reversed-tx-data [[:db/retractEntity [:block/uuid block-uuid]]]}
            {:db-sync/tx-id save-tx-id
             :db-sync/created-at 2
             :db-sync/outliner-op :save-block
             :db-sync/forward-outliner-ops [[:save-block [{:block/uuid block-uuid
                                                            :block/title "local unsynced text"
                                                            :block/parent [:block/uuid parent-uuid]
                                                            :block/page [:block/uuid page-uuid]
                                                            :block/order "a0"}
                                                           {}]]]
             :db-sync/inverse-outliner-ops [[:save-block [{:block/uuid block-uuid
                                                            :block/title ""
                                                            :block/parent [:block/uuid parent-uuid]
                                                            :block/page [:block/uuid page-uuid]
                                                            :block/order "a0"}
                                                           {}]]]
             :db-sync/normalized-tx-data [[:db/add [:block/uuid block-uuid]
                                           :block/title
                                           "local unsynced text"]]
             :db-sync/reversed-tx-data [[:db/retract [:block/uuid block-uuid]
                                         :block/title
                                         "local unsynced text"]
                                        [:db/add [:block/uuid block-uuid]
                                         :block/title
                                         ""]]}])
          (is (nil? (d/entity @conn [:block/uuid block-uuid])))
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/add [:block/uuid parent-uuid] :block/title "remote parent title"]])
          (let [block-after (d/entity @conn [:block/uuid block-uuid])]
            (is (some? block-after))
            (is (= "local unsynced text" (:block/title block-after)))
            (is (= parent-uuid (-> block-after :block/parent :block/uuid)))))))))

(deftest reaction-remove-enqueues-pending-sync-tx-test
  (testing "removing a reaction should enqueue tx for db-sync"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:toggle-reaction [(:block/uuid parent) "+1" nil]]]
                      local-tx-meta)
          (let [reaction-eid (-> (d/datoms @conn :avet :logseq.property.reaction/target (:db/id parent))
                                 first
                                 :e)
                before-count (count (#'sync-apply/pending-txs test-repo))]
            (is (some? reaction-eid))
            (apply-ops! conn
                        [[:toggle-reaction [(:block/uuid parent) "+1" nil]]]
                        local-tx-meta)
            (let [after-count (count (#'sync-apply/pending-txs test-repo))]
              (is (> after-count before-count)))))))))

(deftest rebase-drops-pending-reaction-tx-when-target-is-remotely-deleted-test
  (testing "pending reaction tx is dropped when remote rebase deletes its target"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          target-uuid (:block/uuid parent)
          remote-delete-tx (:tx-data (outliner-core/delete-blocks @conn [parent] {}))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:toggle-reaction [target-uuid "+1" nil]]]
                      local-tx-meta)
          (let [pending-before (#'sync-apply/pending-txs test-repo)
                tx-id-before (:tx-id (first pending-before))]
            (is (= 1 (count pending-before)))
            (#'sync-apply/apply-remote-tx!
             test-repo
             nil
             remote-delete-tx)
            (let [pending-after (#'sync-apply/pending-txs test-repo)
                  tx-ent-after (client-op-tx-row client-ops-conn tx-id-before)]
              (is (empty? pending-after))
              (is (some? tx-ent-after))
              (is (= 0 (aget tx-ent-after "pending"))))))))))

(deftest tx-batch-ok-removes-acked-pending-txs-test
  (testing "tx/batch/ok clears inflight and removes acked pending txs"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}
          raw-message (js/JSON.stringify (clj->js {:type "tx/batch/ok"
                                                   :t 1}))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (worker-page/create! conn "Ack Page" :uuid (random-uuid))
          (let [pending-before (#'sync-apply/pending-txs test-repo)
                tx-ids (mapv :tx-id pending-before)]
            (is (seq pending-before))
            (reset! (:inflight client) tx-ids)
            (sync-handle-message/handle-message! test-repo client raw-message)
            (is (= [] @(:inflight client)))
            (is (empty? (#'sync-apply/pending-txs test-repo)))
            (is (= 1 (client-op/get-local-tx test-repo)))))))))

(deftest tx-batch-ok-broadcasts-cleared-pending-state-test
  (let [{:keys [conn client-ops-conn]} (setup-parent-child)
        client {:repo test-repo
                :graph-id "graph-1"
                :inflight (atom [])
                :online-users (atom [])
                :ws-state (atom :open)}
        raw-message (js/JSON.stringify (clj->js {:type "tx/batch/ok"
                                                 :t 1}))
        broadcasts (atom [])]
    (with-datascript-conns conn client-ops-conn
      (fn []
        (worker-page/create! conn "Ack Page" :uuid (random-uuid))
        (reset! (:inflight client)
                (mapv :tx-id (#'sync-apply/pending-txs test-repo)))
        (with-redefs [shared-service/broadcast-to-clients!
                      (fn [event payload]
                        (when (= :rtc-sync-state event)
                          (swap! broadcasts conj payload)))]
          (sync-handle-message/handle-message! test-repo client raw-message))
        (is (= 0 (:unpushed-block-update-count (last @broadcasts))))))))

(deftest tx-batch-ok-removes-only-inflight-acked-pending-txs-test
  (testing "tx/batch/ok should only clear pending txs tracked in inflight"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}
          raw-message (js/JSON.stringify (clj->js {:type "tx/batch/ok"
                                                   :t 1}))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (worker-page/create! conn "Ack Page A" :uuid (random-uuid))
          (worker-page/create! conn "Ack Page B" :uuid (random-uuid))
          (let [pending-before (#'sync-apply/pending-txs test-repo)
                [acked-tx-id unacked-tx-id] (mapv :tx-id pending-before)]
            (is (= 2 (count pending-before)))
            (reset! (:inflight client) [acked-tx-id])
            (sync-handle-message/handle-message! test-repo client raw-message)
            (is (= [] @(:inflight client)))
            (is (= [unacked-tx-id]
                   (mapv :tx-id (#'sync-apply/pending-txs test-repo))))
            (is (= 1 (client-op/get-local-tx test-repo)))))))))

(deftest tx-batch-ok-does-not-anchor-remote-checksum-after-acked-pending-txs-test
  (testing "tx/batch/ok compares the existing local checksum instead of anchoring the remote checksum"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          remote-checksum "bad-remote-checksum"
          *captured (atom nil)
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}
          raw-message (js/JSON.stringify (clj->js {:type "tx/batch/ok"
                                                   :t 1
                                                   :checksum remote-checksum}))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (worker-page/create! conn "Ack Checksum Page" :uuid (random-uuid))
          (let [pending-before (#'sync-apply/pending-txs test-repo)
                tx-ids (mapv :tx-id pending-before)
                local-checksum (sync-checksum/recompute-checksum @conn)]
            (is (seq pending-before))
            (client-op/update-local-checksum test-repo local-checksum (:max-tx @conn))
            (reset! (:inflight client) tx-ids)
            (with-redefs [sync-log-state/rtc-log (fn [type payload]
                                                   (reset! *captured {:type type
                                                                      :payload payload}))]
              (sync-handle-message/handle-message! test-repo client raw-message))
            (is (= [] @(:inflight client)))
            (is (empty? (#'sync-apply/pending-txs test-repo)))
            (is (= 1 (client-op/get-local-tx test-repo)))
            (is (= local-checksum (client-op/get-local-checksum test-repo)))
            (is (= :rtc.log/checksum-mismatch (:type @*captured)))
            (is (= local-checksum (get-in @*captured [:payload :local-checksum])))
            (is (= remote-checksum (get-in @*captured [:payload :remote-checksum])))))))))

(deftest apply-remote-tx-does-not-clear-pending-without-ack-test
  (testing "apply-remote-tx should not clear local pending txs before tx/batch/ok ack"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          parent-uuid (:block/uuid parent)
          block-uuid (random-uuid)
          remote-conn (d/conn-from-db @conn)
          *remote-tx (atom nil)]
      (d/listen! remote-conn ::capture-remote-same-insert
                 (fn [tx-report]
                   (when (seq (:tx-data tx-report))
                     (reset! *remote-tx
                             (db-normalize/normalize-tx-data
                              (:db-after tx-report)
                              (:db-before tx-report)
                              (:tx-data tx-report))))))
      (try
        (with-datascript-conns conn client-ops-conn
          (fn []
            (outliner-core/insert-blocks! conn
                                          [{:block/title "same insert"
                                            :block/uuid block-uuid}]
                                          parent
                                          {:sibling? false
                                           :keep-uuid? true})
            (let [pending-before (#'sync-apply/pending-txs test-repo)
                  pending-before-tx-ids (mapv :tx-id pending-before)
                  remote-parent (d/entity @remote-conn [:block/uuid parent-uuid])]
              (is (= 1 (count pending-before)))
              (outliner-core/insert-blocks! remote-conn
                                            [{:block/title "same insert"
                                              :block/uuid block-uuid}]
                                            remote-parent
                                            {:sibling? false
                                             :keep-uuid? true})
              (is (seq @*remote-tx))
              (#'sync-apply/apply-remote-tx! test-repo nil @*remote-tx)
              (let [pending-after (#'sync-apply/pending-txs test-repo)]
                (is (= pending-before-tx-ids
                       (mapv :tx-id pending-after)))
                (is (= 1 (count pending-after)))))))
        (finally
          (d/unlisten! remote-conn ::capture-remote-same-insert))))))

(deftest tx-batch-ok-stale-ack-does-not-regress-local-or-remote-checksum-state-test
  (testing "stale tx/batch/ok should not regress local tx or latest remote checksum state"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          actual-checksum (sync-checksum/recompute-checksum @conn)
          stale-checksum "ffffffffffffffff"
          latest-tx-prev @db-sync/*repo->latest-remote-tx
          latest-checksum-prev @db-sync/*repo->latest-remote-checksum
          *captured (atom nil)
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}
          raw-message (js/JSON.stringify (clj->js {:type "tx/batch/ok"
                                                   :t 4
                                                   :checksum stale-checksum}))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! db-sync/*repo->latest-remote-tx {test-repo 5})
          (reset! db-sync/*repo->latest-remote-checksum {test-repo actual-checksum})
          (client-op/update-local-tx test-repo 5)
          (client-op/update-local-checksum test-repo actual-checksum (:max-tx @conn))
          (try
            (with-redefs [sync-log-state/rtc-log (fn [type payload]
                                                   (reset! *captured {:type type
                                                                      :payload payload}))]
              (sync-handle-message/handle-message! test-repo client raw-message))
            (is (= [] @(:inflight client)))
            (is (= 5 (client-op/get-local-tx test-repo)))
            (is (= 5 (get @db-sync/*repo->latest-remote-tx test-repo)))
            (is (= actual-checksum (get @db-sync/*repo->latest-remote-checksum test-repo)))
            (is (nil? @*captured))
            (finally
              (reset! db-sync/*repo->latest-remote-tx latest-tx-prev)
              (reset! db-sync/*repo->latest-remote-checksum latest-checksum-prev))))))))

(deftest tx-batch-ok-real-checksum-mismatch-logs-warning-test
  (testing "tx/batch/ok logs warning on true checksum mismatch without throwing"
    (let [{:keys [conn client-ops-conn]} (setup-parent-child)
          stale-checksum "0000000000000000"
          remote-checksum "ffffffffffffffff"
          client {:repo test-repo
                  :graph-id "graph-1"
                  :inflight (atom [])
                  :online-users (atom [])
                  :ws-state (atom :open)}
          raw-message (js/JSON.stringify (clj->js {:type "tx/batch/ok"
                                                   :t 0
                                                   :checksum remote-checksum}))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo stale-checksum (:max-tx @conn))
          (is (= :ok
                 (try
                   (sync-handle-message/handle-message! test-repo client raw-message)
                   :ok
                   (catch :default _error
                     :thrown)))))))))

(deftest local-checksum-stays-in-sync-after-undo-redo-sequence-test
  (testing "insert/delete/indent/outdent with undo-all/redo-all keeps cached checksum aligned"
    (let [{:keys [conn client-ops-conn parent]} (mark-graph-remote! (setup-parent-child))
          inserted-uuid (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
          (d/listen! conn ::checksum-sync
                     (fn [tx-report]
                       (when-not (:batch-tx? @conn)
                         (when (seq (:tx-data tx-report))
                           (db-sync/update-local-sync-checksum! test-repo tx-report)))))
          (try
            (outliner-core/insert-blocks! conn
                                          [{:block/uuid inserted-uuid
                                            :block/title "tmp"}]
                                          parent
                                          {:sibling? false
                                           :keep-uuid? true})
            (let [inserted (d/entity @conn [:block/uuid inserted-uuid])]
              (outliner-core/indent-outdent-blocks! conn [inserted] true)
              (outliner-core/indent-outdent-blocks! conn [inserted] false)
              (outliner-core/delete-blocks @conn [inserted] {}))
            (loop [n 0]
              (let [result (undo-redo/undo test-repo)]
                (when-not (= :frontend.worker.undo-redo/empty-undo-stack result)
                  (when (> n 128)
                    (throw (ex-info "undo loop exceeded" {:count n})))
                  (recur (inc n)))))
            (loop [n 0]
              (let [result (undo-redo/redo test-repo)]
                (when-not (= :frontend.worker.undo-redo/empty-redo-stack result)
                  (when (> n 128)
                    (throw (ex-info "redo loop exceeded" {:count n})))
                  (recur (inc n)))))
            (is (= (sync-checksum/recompute-checksum @conn)
                   (client-op/get-local-checksum test-repo)))
            (finally
              (d/unlisten! conn ::checksum-sync))))))))

(deftest reparent-block-when-cycle-detected-test
  (testing "cycle from remote sync reparent block to page root"
    (let [{:keys [conn parent child1]} (setup-parent-child)]
      (with-datascript-conns conn nil
        (fn []
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/add (:db/id parent) :block/parent (:db/id child1)]
            [:db/add (:db/id child1) :block/parent (:db/id (:block/page parent))]])
          (let [parent' (d/entity @conn (:db/id parent))
                child1' (d/entity @conn (:db/id child1))
                page' (:block/page parent')]
            (is (some? page'))
            (is (= (:db/id child1') (:db/id (:block/parent parent'))))
            (is (= (:db/id page') (:db/id (:block/parent child1'))))))))))

(deftest two-children-cycle-test
  (testing "conflicting parent updates can retain the local cycle shape (2 children)"
    (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
          remote-conn (d/conn-from-db @conn)
          child1-uuid (:block/uuid child1)
          child2-uuid (:block/uuid child2)
          *remote-tx (atom nil)]
      (d/listen! remote-conn ::capture-two-children-cycle-remote
                 (fn [tx-report]
                   (when-not @*remote-tx
                     (reset! *remote-tx
                             (db-normalize/normalize-tx-data
                              (:db-after tx-report)
                              (:db-before tx-report)
                              (:tx-data tx-report))))))
      (with-datascript-conns conn client-ops-conn
        (fn []
          (d/transact! conn [[:db/add (:db/id child1) :block/parent (:db/id child2)]])
          (let [remote-child1 (d/entity @remote-conn [:block/uuid child1-uuid])
                remote-child2 (d/entity @remote-conn [:block/uuid child2-uuid])]
            (outliner-core/move-blocks! remote-conn
                                        [remote-child2]
                                        remote-child1
                                        {:sibling? false}))
          (is (seq @*remote-tx))
          (#'sync-apply/apply-remote-tx! test-repo nil @*remote-tx)
          (let [child1' (d/entity @conn [:block/uuid child1-uuid])
                child2' (d/entity @conn [:block/uuid child2-uuid])]
            (is (= "child 2" (:block/title (:block/parent child1'))))
            (is (= "child 1" (:block/title (:block/parent child2')))))))
      (d/unlisten! remote-conn ::capture-two-children-cycle-remote))))

(deftest three-children-cycle-test
  (testing "conflicting parent updates can retain a cycle shape (3 children)"
    (let [{:keys [conn client-ops-conn child1 child2 child3]} (setup-parent-child)
          remote-conn (d/conn-from-db @conn)
          child1-uuid (:block/uuid child1)
          child2-uuid (:block/uuid child2)
          child3-uuid (:block/uuid child3)
          *remote-txs (atom [])]
      (d/listen! remote-conn ::capture-three-children-cycle-remote
                 (fn [tx-report]
                   (when (seq (:tx-data tx-report))
                     (swap! *remote-txs conj
                            (db-normalize/normalize-tx-data
                             (:db-after tx-report)
                             (:db-before tx-report)
                             (:tx-data tx-report))))))
      (with-datascript-conns conn client-ops-conn
        (fn []
          (d/transact! conn [[:db/add (:db/id child2) :block/parent (:db/id child1)]
                             [:db/add (:db/id child3) :block/parent (:db/id child2)]])
          (let [remote-child1 (d/entity @remote-conn [:block/uuid child1-uuid])
                remote-child2 (d/entity @remote-conn [:block/uuid child2-uuid])
                remote-child3 (d/entity @remote-conn [:block/uuid child3-uuid])]
            (outliner-core/move-blocks! remote-conn
                                        [remote-child2]
                                        remote-child3
                                        {:sibling? false})
            (outliner-core/move-blocks! remote-conn
                                        [remote-child1]
                                        remote-child2
                                        {:sibling? false}))
          (is (= 2 (count @*remote-txs)))
          (#'sync-apply/apply-remote-txs! test-repo nil (mapv (fn [tx-data] {:tx-data tx-data}) @*remote-txs))
          (let [child' (d/entity @conn [:block/uuid child1-uuid])
                child2' (d/entity @conn [:block/uuid child2-uuid])
                child3' (d/entity @conn [:block/uuid child3-uuid])]
            (is (= "child 2" (:block/title (:block/parent child'))))
            (is (= "child 1" (:block/title (:block/parent child2'))))
            (is (= "child 2" (:block/title (:block/parent child3')))))))
      (d/unlisten! remote-conn ::capture-three-children-cycle-remote))))

(deftest ignore-missing-parent-update-after-local-delete-test
  (testing "remote hard delete removes descendants and marks stale local insert as non-pending"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-core/insert-blocks! conn [{:block/title "child 4"}] parent {:sibling? false})
          (let [pending-before (#'sync-apply/pending-txs test-repo)
                tx-id-before (:tx-id (first pending-before))]
            (is (= 1 (count pending-before)))
            (#'sync-apply/apply-remote-tx!
             test-repo
             nil
             (:tx-data (outliner-core/delete-blocks @conn [parent] {})))
            (let [child' (d/entity @conn [:block/uuid child-uuid])
                  pending-after (#'sync-apply/pending-txs test-repo)
                  tx-ent-after (client-op-tx-row client-ops-conn tx-id-before)]
              (is (nil? child'))
              (is (empty? pending-after))
              (is (some? tx-ent-after))
              (is (= 0 (aget tx-ent-after "pending"))))))))))

(deftest missing-parent-after-remote-delete-removes-descendants-test
  (testing "remote hard delete tx removes descendants when full delete tx-data is provided"
    (let [{:keys [conn parent child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)
          remote-delete-tx (:tx-data (outliner-core/delete-blocks @conn [parent] {}))]
      (with-datascript-conns conn nil
        (fn []
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           remote-delete-tx)
          (let [child' (d/entity @conn [:block/uuid child-uuid])]
            (is (nil? child'))))))))

(deftest rebase-drops-local-property-pairs-for-remotely-deleted-property-test
  (testing "remote property deletion removes stale local offline property writes during rebase"
    (let [graph {:properties {:p2 {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn-a (db-test/create-conn-with-blocks graph)
          conn-b (d/conn-from-db @conn-a)
          client-ops-conn (new-client-ops-db)
          remote-tx (atom nil)]
      (d/listen! conn-b ::capture-property-delete-rebase
                 (fn [tx-report]
                   (when-not @remote-tx
                     (reset! remote-tx
                             (db-normalize/normalize-tx-data
                              (:db-after tx-report)
                              (:db-before tx-report)
                              (:tx-data tx-report))))))
      (try
        (with-datascript-conns conn-a client-ops-conn
          (fn []
            (let [local-block (db-test/find-block-by-content @conn-a "local object")
                  property-id :user.property/p2]
              (outliner-property/set-block-property! conn-a
                                                     [:block/uuid (:block/uuid local-block)]
                                                     property-id
                                                     "local value"))
            (outliner-page/delete! conn-b (:block/uuid (d/entity @conn-b :user.property/p2)))
            (#'sync-apply/apply-remote-tx! test-repo nil @remote-tx)
            (let [local-block' (db-test/find-block-by-content @conn-a "local object")
                  validation (db-validate/validate-local-db! @conn-a)]
              (is (nil? (:user.property/p2 local-block')))
              (is (empty? (non-recycle-validation-entities validation))
                  (str (:errors validation))))))
        (finally
          (d/unlisten! conn-b ::capture-property-delete-rebase))))))

(deftest rebase-drops-local-tags-for-remotely-deleted-tag-test
  (testing "remote tag deletion removes stale local offline tag writes during rebase"
    (let [graph {:classes {:Tag1 {}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "local object"}]}]}
          conn-a (db-test/create-conn-with-blocks graph)
          conn-b (d/conn-from-db @conn-a)
          client-ops-conn (new-client-ops-db)
          remote-tx (atom nil)]
      (d/listen! conn-b ::capture-tag-delete-rebase
                 (fn [tx-report]
                   (when-not @remote-tx
                     (reset! remote-tx
                             (db-normalize/normalize-tx-data
                              (:db-after tx-report)
                              (:db-before tx-report)
                              (:tx-data tx-report))))))
      (try
        (with-datascript-conns conn-a client-ops-conn
          (fn []
            (let [local-block (db-test/find-block-by-content @conn-a "local object")
                  tag-id (:db/id (d/entity @conn-a :user.class/Tag1))]
              (ldb/transact! conn-a [[:db/add (:db/id local-block) :block/tags tag-id]]
                             local-tx-meta))
            (outliner-page/delete! conn-b (:block/uuid (d/entity @conn-b :user.class/Tag1)))
            (#'sync-apply/apply-remote-tx! test-repo nil @remote-tx)
            (let [local-block' (db-test/find-block-by-content @conn-a "local object")
                  validation (db-validate/validate-local-db! @conn-a)]
              (is (empty? (:block/tags local-block')))
              (is (empty? (non-recycle-validation-entities validation))
                  (str (:errors validation))))))
        (finally
          (d/unlisten! conn-b ::capture-tag-delete-rebase))))))

(deftest rebase-inserted-page-ref-does-not-keep-stale-ref-to-remotely-deleted-tag-test
  (testing "offline inserted [[tag1]] block keeps text but drops stale block/refs after remote tag deletion"
    (let [graph {:classes {:tag1 {}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks []}]}
          conn-a (db-test/create-conn-with-blocks graph)
          conn-b (d/conn-from-db @conn-a)
          client-ops-conn (new-client-ops-db)
          remote-tx (atom nil)]
      (d/listen! conn-b ::capture-ref-delete-rebase
                 (fn [tx-report]
                   (when-not @remote-tx
                     (reset! remote-tx
                             (db-normalize/normalize-tx-data
                              (:db-after tx-report)
                              (:db-before tx-report)
                              (:tx-data tx-report))))))
      (try
        (with-datascript-conns conn-a client-ops-conn
          (fn []
            (let [page (db-test/find-page-by-title @conn-a "page 1")
                  tag1 (ldb/get-page @conn-a "tag1")
                  result (apply-ops!
                          conn-a
                          [[:insert-blocks
                            [[{:block/title (common-util/format "[[%s]]"
                                                                (:block/uuid tag1))

                               :block/refs [{:block/uuid (:block/uuid tag1)
                                             :block/title "tag1"}]}]
                             (:db/id page)
                             {:sibling? false}]]]
                          {})
                  block-id (:block/uuid (first (:blocks result)))]
              (outliner-page/delete! conn-a (:block/uuid (d/entity @conn-b :user.class/tag1)) {})
              (#'sync-apply/apply-remote-tx! test-repo nil @remote-tx)
              (let [block (d/entity @conn-a [:block/uuid block-id])]
                (is (some? block))
                (is (empty? (:block/refs block)))
                (is (= "tag1" (:block/raw-title block)))))))
        (finally
          (d/unlisten! conn-b ::capture-ref-delete-rebase))))))

(deftest rebase-save-block-inline-tag-recreates-deleted-tag-with-same-ident-test
  (testing "offline save-block with inline tag recreates deleted tag and preserves its db/ident during rebase"
    (let [graph {:classes {:tag4 {}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "hello"}]}]}
          conn-a (db-test/create-conn-with-blocks graph)
          conn-b (d/conn-from-db @conn-a)
          client-ops-conn (new-client-ops-db)
          remote-tx (atom nil)]
      (d/listen! conn-b ::capture-save-inline-tag-rebase
                 (fn [tx-report]
                   (when-not @remote-tx
                     (reset! remote-tx
                             (db-normalize/normalize-tx-data
                              (:db-after tx-report)
                              (:db-before tx-report)
                              (:tx-data tx-report))))))
      (try
        (with-datascript-conns conn-a client-ops-conn
          (fn []
            (let [block (db-test/find-block-by-content @conn-a "hello")
                  block-uuid (:block/uuid block)
                  tag (d/entity @conn-a :user.class/tag4)
                  tag-uuid (:block/uuid tag)
                  tag-ident (:db/ident tag)
                  tag-ref tag]
              (outliner-core/save-block! conn-a
                                         (assoc (into {} block)
                                                :block/title "hello #tag4"
                                                :block/refs #{tag-ref}
                                                :block/tags #{tag-ref})
                                         {})
              (outliner-page/delete! conn-b (:block/uuid (d/entity @conn-b :user.class/tag4)))
              (#'sync-apply/apply-remote-tx! test-repo nil @remote-tx)
              (let [block' (d/entity @conn-a [:block/uuid block-uuid])
                    recreated-tag (d/entity @conn-a [:block/uuid tag-uuid])
                    ref-idents (set (keep :db/ident (:block/refs block')))
                    tag-idents (set (keep :db/ident (:block/tags block')))
                    validation (db-validate/validate-local-db! @conn-a)]
                (is (some? block'))
                (is (some? recreated-tag))
                (is (= tag-ident (:db/ident recreated-tag)))
                (is (= "hello #tag4"
                       (:block/raw-title block')))
                (is (set/subset? #{tag-ident} ref-idents))
                (is (= #{tag-ident} tag-idents))
                (is (empty? (non-recycle-validation-entities validation))
                    (str (:errors validation)))))))
        (finally
          (d/unlisten! conn-b ::capture-save-inline-tag-rebase))))))

(deftest rebase-save-block-inline-tag-keeps-surviving-and-recreates-deleted-with-same-ident-test
  (testing "offline save-block with mixed inline tags keeps surviving refs and recreates deleted tag with same db/ident"
    (let [graph {:classes {:tag1 {}
                           :tag2 {}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "hello"}]}]}
          conn-a (db-test/create-conn-with-blocks graph)
          conn-b (d/conn-from-db @conn-a)
          client-ops-conn (new-client-ops-db)
          remote-tx (atom nil)]
      (d/listen! conn-b ::capture-save-inline-mixed-tag-rebase
                 (fn [tx-report]
                   (when-not @remote-tx
                     (reset! remote-tx
                             (db-normalize/normalize-tx-data
                              (:db-after tx-report)
                              (:db-before tx-report)
                              (:tx-data tx-report))))))
      (try
        (with-datascript-conns conn-a client-ops-conn
          (fn []
            (let [block (db-test/find-block-by-content @conn-a "hello")
                  block-uuid (:block/uuid block)
                  tag1-ref (d/entity @conn-a :user.class/tag1)
                  tag2-ref (d/entity @conn-a :user.class/tag2)
                  tag1-ident (:db/ident tag1-ref)
                  tag2-ident (:db/ident tag2-ref)
                  tag2-uuid (:block/uuid tag2-ref)]
              (outliner-core/save-block! conn-a
                                         (assoc (into {} block)
                                                :block/title "hello #tag1 #tag2"
                                                :block/refs #{tag1-ref tag2-ref}
                                                :block/tags #{tag1-ref tag2-ref})
                                         {})
              (outliner-page/delete! conn-b (:block/uuid (d/entity @conn-b :user.class/tag2)))
              (#'sync-apply/apply-remote-tx! test-repo nil @remote-tx)
              (let [block' (d/entity @conn-a [:block/uuid block-uuid])
                    recreated-tag2 (d/entity @conn-a [:block/uuid tag2-uuid])
                    ref-idents (set (keep :db/ident (:block/refs block')))
                    tag-idents (set (keep :db/ident (:block/tags block')))
                    validation (db-validate/validate-local-db! @conn-a)]
                (is (some? block'))
                (is (some? recreated-tag2))
                (is (= tag2-ident (:db/ident recreated-tag2)))
                (is (= "hello #tag1 #tag2"
                       (:block/raw-title block')))
                (is (set/subset? #{tag1-ident tag2-ident} ref-idents))
                (is (= #{tag1-ident tag2-ident} tag-idents))
                (is (empty? (non-recycle-validation-entities validation))
                    (str (:errors validation)))))))
        (finally
          (d/unlisten! conn-b ::capture-save-inline-mixed-tag-rebase))))))

(deftest cut-paste-parent-with-child-keeps-child-parent-after-sync-test
  (testing "remote tx can retract and recreate target uuid; child should point to recreated parent"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "parent"
                             :build/children [{:block/title "child"}]}
                            {:block/title "target"}]}]})
          parent (db-test/find-block-by-content @conn "parent")
          child (db-test/find-block-by-content @conn "child")
          target (db-test/find-block-by-content @conn "target")
          page-uuid (:block/uuid (:block/page parent))
          parent-uuid (:block/uuid parent)
          child-uuid (:block/uuid child)
          target-uuid (:block/uuid target)
          target-order (:block/order target)
          now 1760000000000]
      (with-datascript-conns conn nil
        (fn []
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/retractEntity [:block/uuid parent-uuid]]
            [:db/retractEntity [:block/uuid target-uuid]]
            [:db/add -1 :block/uuid target-uuid]
            [:db/add -1 :block/title "parent"]
            [:db/add -1 :block/parent [:block/uuid page-uuid]]
            [:db/add -1 :block/page [:block/uuid page-uuid]]
            [:db/add -1 :block/order target-order]
            [:db/add -1 :block/created-at now]
            [:db/add -1 :block/updated-at now]
            [:db/add [:block/uuid child-uuid] :block/parent [:block/uuid target-uuid]]])
          (let [parent' (d/entity @conn [:block/uuid target-uuid])
                child' (d/entity @conn [:block/uuid child-uuid])]
            (is (= "parent" (:block/title parent')))
            (is (= (:db/id parent') (:db/id (:block/parent child'))))))))))

(deftest fix-duplicate-orders-after-rebase-test
  (testing "duplicate order updates are fixed after remote rebase"
    (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
          order (:block/order (d/entity @conn (:db/id child1)))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (d/transact! conn [[:db/add (:db/id child1) :block/title "child 1 local"]])
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/add (:db/id child1) :block/order order]
            [:db/add (:db/id child2) :block/order order]])
          (let [child1' (d/entity @conn (:db/id child1))
                child2' (d/entity @conn (:db/id child2))
                orders [(:block/order child1') (:block/order child2')]]
            (is (every? some? orders))
            (is (= (count orders) (count (distinct orders))))))))))

(deftest offline-journal-template-preserves-remote-edit-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Templates"}
                :blocks [{:block/title "Daily"
                          :build/children [{:block/title "Notes"
                                            :build/children [{:block/title ""}]}]}]}])
        template (db-test/find-block-by-content @conn "Daily")]
    (d/transact! conn [[:db/add (:db/id template) :logseq.property/template-applied-to :logseq.class/Journal]])
    (reset! ldb/*transact-pipeline-fn worker-pipeline/transact-pipeline)
    (with-datascript-conns conn (new-client-ops-db)
      (fn []
        (let [{:keys [tx-data page-uuid]} (outliner-page/create @conn "Dec 16th, 2024" {:today-journal? true})]
          (ldb/transact! conn tx-data {:outliner-op :save-block})
          (let [page (d/entity @conn [:block/uuid page-uuid])
                child (-> page :block/_parent first :block/_parent first)
                child-ref [:block/uuid (:block/uuid child)]
                creation (first (sync-apply/pending-txs test-repo))]
            (is (= "" (:block/title child)))
            (sync-apply/apply-remote-txs!
             test-repo nil
             [{:tx-data (:tx creation)}
              {:tx-data [[:db/add child-ref :block/title "Desktop note"]]}])
            (is (= "Desktop note" (:block/title (d/entity @conn child-ref))))))))))

(deftest create-today-journal-does-not-rewrite-existing-journal-timestamps-test
  (testing "create today journal skips timestamp rewrite when the journal page already exists"
    (let [conn (db-test/create-conn)
          client-ops-conn (new-client-ops-db)
          title "Dec 16th, 2024"]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [[_ page-uuid] (outliner-page/create! conn title {:today-journal? true})
                page (d/entity @conn [:block/uuid page-uuid])
                library-page (ldb/get-built-in-page @conn common-config/library-page-name)]
            (d/transact! conn [[:db/add (:db/id page) :block/parent (:db/id library-page)]])
            (let [created-at-before (:block/created-at (d/entity @conn [:block/uuid page-uuid]))
                  updated-at-before (:block/updated-at (d/entity @conn [:block/uuid page-uuid]))]
              (outliner-page/create! conn title {:today-journal? true})
              (let [page' (d/entity @conn [:block/uuid page-uuid])]
                (is (= created-at-before (:block/created-at page')))
                (is (= updated-at-before (:block/updated-at page')))))))))))

(deftest temp-conn-batch-commit-ignores-transient-invalid-page-parent-test
  (testing "temp conn batch validation should check the final page parent, not transient datoms"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "temporary parent"}]}]})
          temporary-parent (db-test/find-block-by-content @conn "temporary parent")
          page-tag (:db/id (d/entity @conn :logseq.class/Page))
          page-uuid (random-uuid)
          now 1760000000000]
      (ldb/batch-transact-with-temp-conn!
       conn
       {:rtc-tx? true}
       (fn [temp-conn]
         (ldb/transact! temp-conn
                        [{:db/id -1
                          :block/uuid page-uuid
                          :block/title "Reused UUID Page"
                          :block/name "reused uuid page"
                          :block/tags page-tag
                          :block/parent (:db/id temporary-parent)
                          :block/created-at now
                          :block/updated-at now}])
         (ldb/transact! temp-conn
                        [[:db/retract [:block/uuid page-uuid] :block/parent (:db/id temporary-parent)]])))
      (let [entity (d/entity @conn [:block/uuid page-uuid])]
        (is (= "reused uuid page" (:block/name entity)))
        (is (nil? (:block/parent entity)))
        (is (true? (ldb/page? entity)))))))

(deftest fix-duplicate-order-against-existing-sibling-test
  (testing "duplicate order update is fixed when it collides with an existing sibling"
    (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
          child2-order (:block/order (d/entity @conn (:db/id child2)))]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (d/transact! conn [[:db/add (:db/id child1) :block/title "child 1 local"]])
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/add (:db/id child1) :block/order child2-order]])
          (let [child1' (d/entity @conn (:db/id child1))
                child2' (d/entity @conn (:db/id child2))]
            (is (some? (:block/order child1')))
            (is (not= (:block/order child1') (:block/order child2')))))))))

(deftest apply-remote-txs-with-local-changes-rejects-invalid-final-rebase-test
  (testing "invalid reverse/rebase batches are rejected without mutating the live db"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)
          tx-id (random-uuid)
          child-id (:db/id child1)
          child-uuid (:block/uuid child1)
          parent-id (:db/id parent)
          parent-title (:block/title parent)
          original-title (:block/title child1)
          original-created-at (:block/created-at child1)
          original-order (:block/order child1)]
      (with-datascript-conns
        conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at (.now js/Date)
             :db-sync/outliner-op :insert-blocks
             :db-sync/forward-outliner-ops []
             :db-sync/inverse-outliner-ops []
             :db-sync/normalized-tx-data []
             :db-sync/reversed-tx-data
             [[:db/retract child-id :block/title original-title]
              [:db/retract child-id :block/created-at original-created-at]
              [:db/retract child-id :block/order original-order]]}])
          (is (thrown? js/Error
                       (with-silenced-console-error
                         #(#'sync-apply/apply-remote-tx!
                           test-repo
                           nil
                           [[:db/add parent-id :block/title "remote parent"]]))))
          (let [child1' (d/entity @conn [:block/uuid child-uuid])
                parent' (d/entity @conn parent-id)]
            (is (= original-title (:block/title child1')))
            (is (= original-created-at (:block/created-at child1')))
            (is (= original-order (:block/order child1')))
            (is (= parent-title (:block/title parent')))))))))

(deftest two-clients-extends-cycle-test
  (testing "class extends updates from two clients can retain the cycle edges"
    (let [conn (db-test/create-conn)
          client-ops-conn (new-client-ops-db)
          root-id (d/entid @conn :logseq.class/Root)
          tag-id (d/entid @conn :logseq.class/Tag)
          now 1710000000000
          a-uuid (random-uuid)
          b-uuid (random-uuid)]
      (d/transact! conn [{:db/ident :user.class/A
                          :block/uuid a-uuid
                          :block/name "a"
                          :block/title "A"
                          :block/created-at now
                          :block/updated-at now
                          :block/tags #{tag-id}
                          :logseq.property.class/extends #{root-id}}
                         {:db/ident :user.class/B
                          :block/uuid b-uuid
                          :block/name "b"
                          :block/title "B"
                          :block/created-at now
                          :block/updated-at now
                          :block/tags #{tag-id}
                          :logseq.property.class/extends #{root-id}}])
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [a-id (d/entid @conn :user.class/A)
                b-id (d/entid @conn :user.class/B)]
            (d/transact! conn [[:db/add a-id
                                :logseq.property.class/extends
                                b-id]])
            (#'sync-apply/apply-remote-tx!
             test-repo
             nil
             [[:db/add b-id
               :logseq.property.class/extends
               a-id]])
            (let [a (d/entity @conn :user.class/A)
                  b (d/entity @conn :user.class/B)
                  extends-a (set (map :db/ident (:logseq.property.class/extends a)))
                  extends-b (set (map :db/ident (:logseq.property.class/extends b)))]
              (is (contains? extends-a :user.class/B))
              (is (contains? extends-a :logseq.class/Root))
              (is (contains? extends-b :user.class/A)))))))))

(deftest fix-duplicate-orders-with-local-and-remote-new-blocks-test
  (testing "local and remote new sibling blocks at the same location get unique orders"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          parent-id (:db/id parent)
          page-uuid (:block/uuid (:block/page parent))
          remote-uuid-1 (random-uuid)
          remote-uuid-2 (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-core/insert-blocks! conn [{:block/title "local 1"
                                               :block/uuid (random-uuid)}
                                              {:block/title "local 2"
                                               :block/uuid (random-uuid)}]
                                        parent
                                        {:sibling? true})
          (let [local1 (db-test/find-block-by-content @conn "local 1")
                local2 (db-test/find-block-by-content @conn "local 2")]
            (#'sync-apply/apply-remote-tx!
             test-repo
             nil
             [[:db/add -1 :block/uuid remote-uuid-1]
              [:db/add -1 :block/title "remote 1"]
              [:db/add -1 :block/parent [:block/uuid page-uuid]]
              [:db/add -1 :block/page [:block/uuid page-uuid]]
              [:db/add -1 :block/order (:block/order local1)]
              [:db/add -1 :block/updated-at 1768308019312]
              [:db/add -1 :block/created-at 1768308019312]
              [:db/add -2 :block/uuid remote-uuid-2]
              [:db/add -2 :block/title "remote 2"]
              [:db/add -2 :block/parent [:block/uuid page-uuid]]
              [:db/add -2 :block/page [:block/uuid page-uuid]]
              [:db/add -2 :block/order (:block/order local2)]
              [:db/add -2 :block/updated-at 1768308019312]
              [:db/add -2 :block/created-at 1768308019312]]))
          (let [parent' (d/entity @conn parent-id)
                children (vec (:block/_parent parent'))
                orders (map :block/order children)]
            (is (every? some? orders))
            (is (= (count orders) (count (distinct orders))))))))))

(deftest rebase-preserves-pending-tx-boundaries-test
  (testing "pending txs stay separate after remote rebase"
    (let [{:keys [conn client-ops-conn parent child1 child2]} (setup-parent-child)]
      (with-redefs [db-sync/enqueue-local-tx!
                    (let [orig db-sync/enqueue-local-tx!]
                      (fn [repo tx-report]
                        (when-not (:rtc-tx? (:tx-meta tx-report))
                          (orig repo tx-report))))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (d/transact! conn [[:db/add (:db/id child1) :block/title "child 1 local"]])
            (d/transact! conn [[:db/add (:db/id child2) :block/title "child 2 local"]])
            (let [pending-before (#'sync-apply/pending-txs test-repo)
                  tx-ids-before (mapv :tx-id pending-before)]
              (is (= 2 (count pending-before)))
              (#'sync-apply/apply-remote-tx!
               test-repo
               nil
               [[:db/add (:db/id parent) :block/title "parent remote"]])
              (let [pending-after (#'sync-apply/pending-txs test-repo)
                    tx-ids-after (mapv :tx-id pending-after)]
                (is (= 2 (count pending-after)))
                (is (= tx-ids-before tx-ids-after))
                (is (= 2 (count (distinct tx-ids-after))))))))))))

(deftest remote-rebase-tx-is-not-enqueued-as-local-pending-test
  (testing "remote rebase tx reports are applied as remote data, not new local pending txs"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (d/transact! conn [[:db/add (:db/id child1) :block/title "child local"]])
          (let [pending-before (#'sync-apply/pending-txs test-repo)
                tx-ids-before (mapv :tx-id pending-before)]
            (is (= 1 (count pending-before)))
            (#'sync-apply/apply-remote-txs!
             test-repo
             nil
             [{:tx-data [[:db/add (:db/id parent) :block/title "remote rebase"]]
               :outliner-op :rebase}])
            (let [pending-after (#'sync-apply/pending-txs test-repo)
                  tx-ids-after (mapv :tx-id pending-after)]
              (is (= 1 (count pending-after)))
              (is (= tx-ids-before tx-ids-after))
              (is (= :rebase (:outliner-op (first pending-after)))))))))))

(deftest rebase-keeps-original-created-at-for-pending-tx-test
  (testing "rebasing a pending tx should keep its original created-at ordering key"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)]
      (with-redefs [db-sync/enqueue-local-tx!
                    (let [orig db-sync/enqueue-local-tx!]
                      (fn [repo tx-report]
                        (when-not (:rtc-tx? (:tx-meta tx-report))
                          (orig repo tx-report))))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (d/transact! conn [[:db/add (:db/id child1) :block/title "child 1 local"]])
            (let [{:keys [tx-id]} (first (#'sync-apply/pending-txs test-repo))
                  created-at-before (some-> (client-op-tx-row client-ops-conn tx-id)
                                            (aget "created_at"))]
              (is (number? created-at-before))
              (loop []
                (when (<= (.now js/Date) created-at-before)
                  (recur)))
              (#'sync-apply/apply-remote-tx!
               test-repo
               nil
               [[:db/add (:db/id parent) :block/title "parent remote"]])
              (let [created-at-after (some-> (client-op-tx-row client-ops-conn tx-id)
                                             (aget "created_at"))]
                (is (= created-at-before created-at-after))))))))))

(deftest persist-local-tx-keeps-created-at-for-existing-tx-id-test
  (testing "persisting an existing tx-id should preserve created-at ordering"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          tx-id (random-uuid)
          child-id (:db/id child1)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (with-redefs [undo-redo/gen-undo-ops! (fn [& _] nil)]
            (let [tx-report-1 (d/with @conn
                                      [[:db/add child-id :block/title "created-at-v1"]]
                                      (assoc local-tx-meta
                                             :db-sync/tx-id tx-id
                                             :outliner-op :save-block))
                  {:keys [normalized-tx-data reversed-datoms]}
                  (#'sync-apply/normalize-rebased-pending-tx tx-report-1)]
              (#'sync-apply/persist-local-tx! test-repo tx-report-1 normalized-tx-data reversed-datoms)
              (let [created-at-before (some-> (client-op-tx-row client-ops-conn tx-id)
                                              (aget "created_at"))]
                (is (number? created-at-before))
                (loop []
                  (when (<= (.now js/Date) created-at-before)
                    (recur)))
                (let [tx-report-2 (d/with @conn
                                          [[:db/add child-id :block/title "created-at-v2"]]
                                          (assoc local-tx-meta
                                                 :db-sync/tx-id tx-id
                                                 :outliner-op :rebase))
                      {:keys [normalized-tx-data reversed-datoms]}
                      (#'sync-apply/normalize-rebased-pending-tx tx-report-2)]
                  (#'sync-apply/persist-local-tx! test-repo tx-report-2 normalized-tx-data reversed-datoms)
                  (let [created-at-after (some-> (client-op-tx-row client-ops-conn tx-id)
                                                 (aget "created_at"))]
                    (is (= created-at-before created-at-after))))))))))))

(deftest rebase-keeps-pending-when-rebased-empty-test
  (testing "rebased-empty pending txs can be dropped when raw tx replay produces no change"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)]
      (with-redefs [db-sync/enqueue-local-tx!
                    (let [orig db-sync/enqueue-local-tx!]
                      (fn [repo tx-report]
                        (when-not (:rtc-tx? (:tx-meta tx-report))
                          (orig repo tx-report))))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (d/transact! conn [[:db/add (:db/id child1) :block/title "same"]])
            (let [pending-before (#'sync-apply/pending-txs test-repo)]
              (is (= 1 (count pending-before)))
              (#'sync-apply/apply-remote-tx!
               test-repo
               nil
               [[:db/add (:db/id child1) :block/title "same"]])
              (let [pending-after (#'sync-apply/pending-txs test-repo)]
                (is (empty? pending-after))))))))))

(deftest apply-remote-tx-collapsed-encrypted-title-update-test
  (testing "decrypted tx that collapses old/new encrypted titles should keep title instead of retracting it"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          child-uuid (:block/uuid child1)
          title (:block/title child1)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/add [:block/uuid child-uuid] :block/title title]
            [:db/retract [:block/uuid child-uuid] :block/title title]])
          (is (= title
                 (:block/title (d/entity @conn [:block/uuid child-uuid])))))))))

(deftest rebase-later-tx-for-new-block-uses-lookup-ref-test
  (testing "rebased tx after creating a block should use lookup ref instead of stale tempid"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)]
      (with-redefs [db-sync/enqueue-local-tx!
                    (let [orig db-sync/enqueue-local-tx!]
                      (fn [repo tx-report]
                        (when-not (:rtc-tx? (:tx-meta tx-report))
                          (orig repo tx-report))))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (outliner-core/insert-blocks! conn [{:block/title "temp for lookup"}] parent {:sibling? false})
            (let [block (db-test/find-block-by-content @conn "temp for lookup")
                  block-uuid (:block/uuid block)]
              (outliner-core/save-block! conn {:block/uuid block-uuid
                                               :block/title "temp for lookup updated"})
              (let [pending-before (#'sync-apply/pending-txs test-repo)
                    pending-count-before (count pending-before)]
                (is (<= 2 pending-count-before))
                (#'sync-apply/apply-remote-tx!
                 test-repo
                 nil
                 [[:db/add (:db/id parent) :block/title "parent remote"]])
                (let [pending (#'sync-apply/pending-txs test-repo)
                      expected-row [:db/add [:block/uuid block-uuid] :block/title "temp for lookup updated"]
                      save-block-tx (some (fn [{:keys [tx]}]
                                            (let [tx-rows (mapv (fn [[op e a v _t]]
                                                                  [op e a v])
                                                                tx)]
                                              (when (some #(= expected-row %) tx-rows)
                                                tx)))
                                          pending)]
                  (is (some? save-block-tx))
                  (is (not-any? string?
                                (keep second save-block-tx))))))))))))

(deftest rebase-drops-stale-raw-pending-tx-with-missing-history-ops-test
  (testing "legacy rebase rows without history ops should fallback to transact replay and be dropped when stale"
    (let [{:keys [conn client-ops-conn child1]} (setup-parent-child)
          block-uuid (:block/uuid child1)
          previous-title (:block/title child1)
          tx-id (random-uuid)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at 1
             :db-sync/outliner-op :rebase
             :db-sync/forward-outliner-ops nil
             :db-sync/inverse-outliner-ops nil
             :db-sync/normalized-tx-data
             [[:db/add [:block/uuid block-uuid]
               :block/title
               "stale raw value"]]
             :db-sync/reversed-tx-data
             [[:db/add [:block/uuid block-uuid]
               :block/title
               previous-title]]}])
          (is (= 1 (count (#'sync-apply/pending-txs test-repo))))
          (#'sync-apply/apply-remote-txs!
           test-repo
           nil
           [{:tx-data [[:db/retractEntity [:block/uuid block-uuid]]]}])
          (is (empty? (#'sync-apply/pending-txs test-repo))))))))

(deftest rebase-replays-title-only-raw-pending-tx-without-history-ops-test
  (testing "metadata-less title-only raw pending tx is replayed from raw tx during rebase"
    (let [{:keys [conn client-ops-conn child1 parent]} (setup-parent-child)
          block-uuid (:block/uuid child1)
          previous-title (:block/title child1)
          parent-uuid (:block/uuid parent)
          tx-id (random-uuid)
          local-title "local raw title"]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at 1
             :db-sync/outliner-op nil
             :db-sync/forward-outliner-ops nil
             :db-sync/inverse-outliner-ops nil
             :db-sync/normalized-tx-data
             [[:db/add [:block/uuid block-uuid]
               :block/title
               local-title]]
             :db-sync/reversed-tx-data
             [[:db/add [:block/uuid block-uuid]
               :block/title
               previous-title]]}])
          (#'sync-apply/apply-remote-txs!
           test-repo
           nil
           [{:tx-data [[:db/add [:block/uuid parent-uuid] :block/title "parent remote"]]}])
          (let [pending (#'sync-apply/pending-txs test-repo)]
            (is (= local-title (:block/title (d/entity @conn [:block/uuid block-uuid]))))
            (is (= 1 (count pending)))))))))

(deftest rebase-raw-pending-insert-follows-parent-to-new-page-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "page 1"}
                                   :blocks [{:block/title "parent"}]}
                                  {:page {:block/title "page 2"}}]})
        parent (db-test/find-block-by-content @conn "parent")
        source [:block/uuid (:block/uuid (:block/page parent))]
        destination [:block/uuid (:block/uuid (db-test/find-page-by-title @conn "page 2"))]
        parent-ref [:block/uuid (:block/uuid parent)]
        child-uuid (random-uuid)
        child-ref [:block/uuid child-uuid]
        server-conn (d/conn-from-db @conn)
        local-insert [[:db/add "offline-child" :block/uuid child-uuid]
                      [:db/add "offline-child" :block/title "offline child"]
                      [:db/add "offline-child" :block/created-at 100]
                      [:db/add "offline-child" :block/updated-at 100]
                      [:db/add "offline-child" :block/parent parent-ref]
                      [:db/add "offline-child" :block/page source]
                      [:db/add "offline-child" :block/order "a0"]]
        remote-move [[:db/add parent-ref :block/parent destination]
                     [:db/add parent-ref :block/page destination]]]
    (d/transact! conn local-insert)
    (d/transact! server-conn remote-move)
    (with-datascript-conns conn (new-client-ops-db)
      (fn []
        (seed-client-op-txs! test-repo
                             [{:db-sync/tx-id (random-uuid)
                               :db-sync/outliner-op :rebase
                               :db-sync/normalized-tx-data local-insert
                               :db-sync/reversed-tx-data [[:db/retractEntity child-ref]]}])
        (#'sync-apply/apply-remote-txs! test-repo nil [{:tx-data remote-move}])
        (let [pending (#'sync-apply/pending-txs test-repo)
              child (d/entity @conn child-ref)]
          (is (= 1 (count pending)))
          (is (= (second parent-ref) (-> child :block/parent :block/uuid)))
          (is (= (second destination) (-> child :block/page :block/uuid)))
          (doseq [{:keys [tx]} pending]
            (d/transact! server-conn (tx-sanitize/sanitize-tx @server-conn tx)))
          (is (= (sync-checksum/recompute-checksum @server-conn)
                 (sync-checksum/recompute-checksum @conn))))))))

(deftest rebase-preserves-pending-order-repair-test
  (doseq [remote-move? [false true]]
    (testing (if remote-move? "the remote move resolves the duplicate" "the duplicate still needs repair")
      (let [{:keys [conn client-ops-conn a-child-1 parent-b]} (setup-two-parents)
            child2 (db-test/find-block-by-content @conn "a child 2")
            child1-ref [:block/uuid (:block/uuid a-child-1)]
            child2-ref [:block/uuid (:block/uuid child2)]
            parent-ref [:block/uuid (:block/uuid parent-b)]
            move-order "az"
            collision (d/transact! conn [[:db/add child1-ref :block/order "a0"]
                                         [:db/add child2-ref :block/order "a0"]])
            server-conn (d/conn-from-db @conn)
            repair (sync-order/fix-duplicate-orders! conn (:tx-data collision) {:outliner-op :fix})
            orders (fn [db] (mapv #(:block/order (d/entity db %)) [child1-ref child2-ref]))
            repaired-orders (orders @conn)
            {:keys [normalized-tx-data reversed-datoms]} (sync-apply/normalize-rebased-pending-tx repair)
            remote-edit (if remote-move?
                          [[:db/add child1-ref :block/parent parent-ref]
                           [:db/add child1-ref :block/order move-order]]
                          [[:db/add child2-ref :block/title "remote child"]])
            tx-id (random-uuid)]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (seed-client-op-txs!
             test-repo
             [{:db-sync/tx-id tx-id
               :db-sync/outliner-op :fix
               :db-sync/normalized-tx-data normalized-tx-data
               :db-sync/reversed-tx-data reversed-datoms}])
            (d/transact! server-conn remote-edit)
            (#'sync-apply/apply-remote-txs! test-repo nil [{:tx-data remote-edit}])
            (let [pending (#'sync-apply/pending-txs test-repo)]
              (if remote-move?
                (do
                  (is (empty? pending))
                  (is (= (:block/uuid parent-b)
                         (:block/uuid (:block/parent (d/entity @conn child1-ref)))))
                  (is (= [move-order "a0"] (orders @conn))))
                (do
                  (is (= [[tx-id :fix]] (mapv (juxt :tx-id :outliner-op) pending)))
                  (is (= repaired-orders (orders @conn)))
                  (doseq [{:keys [tx]} pending]
                    (d/transact! server-conn tx))))
              (is (= (sync-checksum/recompute-checksum @server-conn)
                     (sync-checksum/recompute-checksum @conn))))))))))

(deftest rebase-keeps-fix-pending-tx-with-empty-reversed-data-test
  (testing "schema fix txs with no reverse data should not be replayed as local rebases"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)
          tx-id (random-uuid)
          parent-uuid (:block/uuid parent)
          child-uuid (:block/uuid child1)
          fix-title "local fix title"]
      (d/transact! conn [[:db/add [:block/uuid parent-uuid] :block/title fix-title]])
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at 1
             :db-sync/outliner-op :fix
             :db-sync/normalized-tx-data
             [[:db/add [:block/uuid parent-uuid] :block/title fix-title]]
             :db-sync/reversed-tx-data []}])
          (#'sync-apply/apply-remote-txs!
           test-repo
           nil
           [{:tx-data [[:db/add [:block/uuid child-uuid] :block/title "remote child"]]}])
          (let [pending-after (#'sync-apply/pending-tx-by-id test-repo tx-id)]
            (is (= fix-title
                   (:block/title (d/entity @conn [:block/uuid parent-uuid]))))
            (is (= "remote child"
                   (:block/title (d/entity @conn [:block/uuid child-uuid]))))
            (is (= :fix (:outliner-op pending-after)))))))))

(deftest rebase-keeps-no-op-fix-pending-tx-with-empty-reversed-data-test
  (testing "schema fix txs with no reverse data should stay upload-only even when remote already applied the same tx"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          tx-id (random-uuid)
          parent-uuid (:block/uuid parent)
          fix-title "remote already fixed"]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at 1
             :db-sync/outliner-op :fix
             :db-sync/normalized-tx-data
             [[:db/add [:block/uuid parent-uuid] :block/title fix-title]]
             :db-sync/reversed-tx-data []}])
          (#'sync-apply/apply-remote-txs!
           test-repo
           nil
           [{:tx-data [[:db/add [:block/uuid parent-uuid] :block/title fix-title]]}])
          (is (= fix-title
                 (:block/title (d/entity @conn [:block/uuid parent-uuid]))))
          (let [pending-after (#'sync-apply/pending-tx-by-id test-repo tx-id)]
            (is (= :fix (:outliner-op pending-after)))))))))

(deftest remote-log-uuid-string-scalar-values-stay-scalar-test
  (testing "log-shaped remote history txs should only resolve UUID strings on ref attrs"
    (let [{:keys [conn]} (setup-parent-child)
          title-uuid #uuid "6a4970da-145c-430f-ba25-869617b87b1d"
          title-uuid-str (str title-uuid)
          class-temp-id "6a4970e3-275b-4d99-bc0e-04616f55afb9"
          history-t 536872354]
      (d/transact! conn [{:block/uuid title-uuid
                          :block/title "existing page with UUID title text"
                          :block/name "existing page with UUID title text"}])
      (let [title-entity-id (:db/id (d/entity @conn [:block/uuid title-uuid]))]
        (is (= [:db/add class-temp-id :block/title title-uuid-str history-t]
               (#'sync-apply/resolve-temp-id
                @conn
                [:db/add class-temp-id :block/title title-uuid-str history-t])))
        (is (= [:db/add class-temp-id :block/name title-uuid-str history-t]
               (#'sync-apply/resolve-temp-id
                @conn
                [:db/add class-temp-id :block/name title-uuid-str history-t])))
        (is (= [:db/add class-temp-id :block/refs title-entity-id history-t]
               (#'sync-apply/resolve-temp-id
                @conn
                [:db/add class-temp-id :block/refs title-uuid-str history-t])))))))

(deftest reverse-tx-data-create-property-text-block-restores-base-db-test
  (testing "reverse-tx-data for create-property-text-block should restore the base db"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:default "foo"}}
                           {:block/title "b2"}]}])
          tx-reports* (atom [])]
      (d/listen! conn ::capture-create-property-text-block
                 (fn [tx-report]
                   (swap! tx-reports* conj tx-report)))
      (try
        (let [base-db @conn
              block-before (db-test/find-block-by-content base-db "b2")]
          (outliner-property/create-property-text-block! conn (:db/id block-before) :user.property/default "" {})
          (let [db-after @conn
                block-after (db-test/find-block-by-content db-after "b2")
                value-block (:user.property/default block-after)
                value-uuid (:block/uuid value-block)
                reversed-rows (mapv (fn [{:keys [db-before db-after tx-data]}]
                                      (#'sync-apply/reverse-tx-data db-before db-after tx-data))
                                    @tx-reports*)
                restored-db (reduce (fn [db reversed]
                                      (:db-after (d/with db reversed)))
                                    db-after
                                    (reverse reversed-rows))
                block-restored (db-test/find-block-by-content restored-db "b2")]
            (is (= 1 (count @tx-reports*)))
            (is (some seq reversed-rows))
            (is (nil? (:user.property/default block-restored)))
            (is (= (select-keys block-before [:block/uuid :block/title :block/order])
                   (select-keys block-restored [:block/uuid :block/title :block/order])))
            (is (nil? (d/entity restored-db [:block/uuid value-uuid])))))
        (finally
          (d/unlisten! conn ::capture-create-property-text-block))))))

(deftest pending-reversed-txs-for-multiple-status-changes-restore-base-db-test
  (testing "fresh persisted reversed tx rows from repeated status changes should restore the base db"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "task"
                             :build/properties {:status "Todo"}}]}]})
          client-ops-conn (new-client-ops-db)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [base-db @conn
                block-before (db-test/find-block-by-content base-db "task")
                block-uuid (:block/uuid block-before)
                base-status (some-> (:logseq.property/status block-before) :db/ident)
                base-tags (set (map :db/ident (:block/tags block-before)))
                base-history-count (count (d/q '[:find ?h
                                                 :in $ ?block
                                                 :where [?h :logseq.property.history/block ?block]]
                                               base-db
                                               (:db/id block-before)))]
            (outliner-property/set-block-property! conn (:db/id block-before) :logseq.property/status "Doing")
            (outliner-property/set-block-property! conn (:db/id block-before) :logseq.property/status "Todo")
            (outliner-property/set-block-property! conn (:db/id block-before) :logseq.property/status "Doing")
            (let [pending (#'sync-apply/pending-txs test-repo)
                  restored-db (reduce (fn [db {:keys [reversed-tx]}]
                                        (:db-after (d/with db reversed-tx)))
                                      @conn
                                      (reverse pending))
                  block-restored (d/entity restored-db [:block/uuid block-uuid])
                  restored-history-count (count (d/q '[:find ?h
                                                       :in $ ?block
                                                       :where [?h :logseq.property.history/block ?block]]
                                                     restored-db
                                                     (:db/id block-restored)))]
              (is (= 3 (count pending)))
              (is (= base-status
                     (some-> (:logseq.property/status block-restored) :db/ident)))
              (is (= base-tags
                     (set (map :db/ident (:block/tags block-restored)))))
              (is (= base-history-count restored-history-count)))))))))

(deftest pending-reversed-txs-for-batch-status-changes-restore-base-db-test
  (testing "fresh persisted reversed tx rows from repeated batch status changes should restore the base db"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "task"
                             :build/properties {:status "Todo"}}]}]})
          client-ops-conn (new-client-ops-db)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (let [base-db @conn
                block-before (db-test/find-block-by-content base-db "task")
                block-uuid (:block/uuid block-before)
                status-doing (:db/id (d/entity base-db :logseq.property/status.doing))
                status-todo (:db/id (d/entity base-db :logseq.property/status.todo))
                base-status (some-> (:logseq.property/status block-before) :db/ident)
                base-tags (set (map :db/ident (:block/tags block-before)))
                base-history-count (count (d/q '[:find ?h
                                                 :in $ ?block
                                                 :where [?h :logseq.property.history/block ?block]]
                                               base-db
                                               (:db/id block-before)))]
            (outliner-property/batch-set-property! conn [(:db/id block-before)] :logseq.property/status status-doing {:entity-id? true})
            (outliner-property/batch-set-property! conn [(:db/id block-before)] :logseq.property/status status-todo {:entity-id? true})
            (outliner-property/batch-set-property! conn [(:db/id block-before)] :logseq.property/status status-doing {:entity-id? true})
            (let [pending (#'sync-apply/pending-txs test-repo)
                  restored-db (reduce (fn [db {:keys [reversed-tx]}]
                                        (:db-after (d/with db reversed-tx)))
                                      @conn
                                      (reverse pending))
                  block-restored (d/entity restored-db [:block/uuid block-uuid])
                  restored-history-count (count (d/q '[:find ?h
                                                       :in $ ?block
                                                       :where [?h :logseq.property.history/block ?block]]
                                                     restored-db
                                                     (:db/id block-restored)))]
              (is (= 3 (count pending)))
              (is (= base-status
                     (some-> (:logseq.property/status block-restored) :db/ident)))
              (is (= base-tags
                     (set (map :db/ident (:block/tags block-restored)))))
              (is (= base-history-count restored-history-count)))))))))

(deftest normalize-rebased-pending-tx-keeps-reconstructive-reverse-for-retract-entity-test
  (testing "rebased pending tx should keep non-empty reverse datoms even when forward tx collapses to retractEntity"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "target"}]}]})
          target (db-test/find-block-by-content @conn "target")
          target-uuid (:block/uuid target)
          db-before @conn
          tx-report (d/with db-before
                            [[:db/retractEntity [:block/uuid target-uuid]]]
                            {})
          {:keys [normalized-tx-data reversed-datoms]}
          (#'sync-apply/normalize-rebased-pending-tx
           {:db-before db-before
            :db-after (:db-after tx-report)
            :tx-data (:tx-data tx-report)
            :remote-tx-data-set #{}})
          restored-db (:db-after (d/with (:db-after tx-report) reversed-datoms))]
      (is (= [[:db/retractEntity [:block/uuid target-uuid]]]
             normalized-tx-data))
      (is (seq reversed-datoms))
      (is (= target-uuid
             (-> (d/entity restored-db [:block/uuid target-uuid]) :block/uuid))))))

(deftest reverse-tx-data-delete-and-recreate-same-uuid-remains-reversible-test
  (testing "reverse tx-data should remain valid when a tx retracts and recreates the same block uuid"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "old"}]}]})
          target (db-test/find-block-by-content @conn "old")
          target-uuid (:block/uuid target)
          page-uuid (:block/uuid (:block/page target))
          original-order (:block/order target)
          db-before @conn
          tx-report (d/with db-before
                            [[:db/retractEntity [:block/uuid target-uuid]]
                             [:db/add -1 :block/uuid target-uuid]
                             [:db/add -1 :block/title "new"]
                             [:db/add -1 :block/parent [:block/uuid page-uuid]]
                             [:db/add -1 :block/page [:block/uuid page-uuid]]
                             [:db/add -1 :block/order original-order]]
                            {})
          reversed-datoms (#'sync-apply/reverse-tx-data
                           db-before
                           (:db-after tx-report)
                           (:tx-data tx-report))
          reverse-conn (d/conn-from-db (:db-after tx-report))]
      (is (some? (d/entity (:db-after tx-report) [:block/uuid target-uuid])))
      (ldb/transact! reverse-conn reversed-datoms {:outliner-op :reverse-test})
      (let [restored (d/entity @reverse-conn [:block/uuid target-uuid])]
        (is (some? restored))
        (is (= "old" (:block/title restored)))
        (is (= page-uuid (some-> restored :block/page :block/uuid)))
        (is (= page-uuid (some-> restored :block/parent :block/uuid)))))))

(deftest rebase-preserves-title-when-reversed-tx-ids-change-test
  (testing "rebase keeps local title when reverse tx gets a new tx id"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "old"}]}]})
          client-ops-conn (new-client-ops-db)
          block (db-test/find-block-by-content @conn "old")]
      (with-redefs [db-sync/enqueue-local-tx!
                    (let [orig db-sync/enqueue-local-tx!]
                      (fn [repo tx-report]
                        (when-not (:rtc-tx? (:tx-meta tx-report))
                          (orig repo tx-report))))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (apply-ops! conn
                        [[:save-block [{:block/uuid (:block/uuid block)
                                        :block/title "test"} nil]]]
                        local-tx-meta)
            (is (= 1 (count (#'sync-apply/pending-txs test-repo))))
            (#'sync-apply/apply-remote-tx!
             test-repo
             nil
             [[:db/add (:db/id block) :block/updated-at 1710000000000]])
            (let [block' (d/entity @conn (:db/id block))]
              (is (= "test" (:block/title block'))))))))))

(deftest sync-conflict-store-roundtrip-test
  (testing "sync title conflicts are stored outside graph data and returned by block uuid"
    (let [client-ops-conn (new-client-ops-db)
          block-uuid (random-uuid)]
      (with-datascript-conns (db-test/create-conn-with-blocks
                              {:pages-and-blocks
                               [{:page {:block/title "page 1"}
                                 :blocks [{:block/title "target"}]}]})
        client-ops-conn
        (fn []
          (client-op/add-sync-conflicts!
           test-repo
           [{:block-uuid block-uuid
             :attr :block/title
             :value "remote title"
             :remote-t 42}])
          (is (= [{:block-uuid block-uuid
                   :attr :block/title
                   :value "remote title"
                   :remote-t 42}]
                 (mapv #(select-keys % [:block-uuid :attr :value :remote-t])
                       (client-op/get-sync-conflicts test-repo block-uuid)))))))))

(deftest sync-title-conflict-store-keeps-only-latest-non-empty-value-test
  (testing "newer title conflicts replace previous title conflicts for the block"
    (let [client-ops-conn (new-client-ops-db)
          block-uuid (random-uuid)]
      (with-datascript-conns (db-test/create-conn-with-blocks
                              {:pages-and-blocks
                               [{:page {:block/title "page 1"}
                                 :blocks [{:block/title "target"}]}]})
        client-ops-conn
        (fn []
          (client-op/add-sync-conflicts!
           test-repo
           [{:block-uuid block-uuid
             :attr :block/title
             :value "first remote title"
             :remote-t 42}
            {:block-uuid block-uuid
             :attr :block/title
             :value ""
             :remote-t 43}
            {:block-uuid block-uuid
             :attr :block/title
             :value "latest remote title"
             :remote-t 44}])
          (is (= [{:block-uuid block-uuid
                   :attr :block/title
                   :value "latest remote title"
                   :remote-t 44}]
                 (mapv #(select-keys % [:block-uuid :attr :value :remote-t])
                       (client-op/get-sync-conflicts test-repo block-uuid))))
          (client-op/add-sync-conflicts!
           test-repo
           [{:block-uuid block-uuid
             :attr :block/title
             :value ""
             :remote-t 45}])
          (is (empty? (client-op/get-sync-conflicts test-repo block-uuid))))))))

(deftest sync-conflict-clear-test
  (testing "resolved sync conflicts are removed for the block"
    (let [client-ops-conn (new-client-ops-db)
          block-uuid (random-uuid)
          other-block-uuid (random-uuid)]
      (with-datascript-conns (db-test/create-conn-with-blocks
                              {:pages-and-blocks
                               [{:page {:block/title "page 1"}
                                 :blocks [{:block/title "target"}]}]})
        client-ops-conn
        (fn []
          (client-op/add-sync-conflicts!
           test-repo
           [{:block-uuid block-uuid
             :attr :block/title
             :value "remote title"
             :remote-t 42}
            {:block-uuid other-block-uuid
             :attr :block/title
             :value "other remote title"
             :remote-t 43}])
          (client-op/clear-sync-conflicts! test-repo block-uuid)
          (is (empty? (client-op/get-sync-conflicts test-repo block-uuid)))
          (is (= ["other remote title"]
                 (mapv :value (client-op/get-sync-conflicts test-repo other-block-uuid)))))))))

(deftest rebase-saves-remote-title-and-name-conflicts-test
  (testing "remote title/name changes that conflict with pending local edits are saved for manual resolution"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "old page"}
                   :blocks [{:block/title "old block"}]}]})
          client-ops-conn (new-client-ops-db)
          page (db-test/find-page-by-title @conn "old page")
          block (db-test/find-block-by-content @conn "old block")
          page-uuid (:block/uuid page)
          block-uuid (:block/uuid block)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn
                      [[:save-block [{:block/uuid block-uuid
                                      :block/title "local block"} nil]]
                       [:save-block [{:block/uuid page-uuid
                                      :block/title "local page"} nil]]]
                      local-tx-meta)
          (is (seq (#'sync-apply/pending-txs test-repo)))
          (#'sync-apply/apply-remote-txs!
           test-repo
           nil
           [{:t 10
             :tx-data [[:db/add [:block/uuid block-uuid] :block/title "remote block"]
                       [:db/add [:block/uuid page-uuid] :block/title "remote page"]]}])
          (is (= "local block" (:block/title (d/entity @conn [:block/uuid block-uuid]))))
          (is (= "local page" (:block/title (d/entity @conn [:block/uuid page-uuid]))))
          (is (= #{{:block-uuid (str block-uuid)
                    :attr "block/title"
                    :value "remote block"}
                   {:block-uuid (str page-uuid)
                    :attr "block/title"
                    :value "remote page"}}
                 (set (concat (sync-conflict-rows client-ops-conn block-uuid)
                              (sync-conflict-rows client-ops-conn page-uuid))))))))))

(deftest rebase-does-not-leave-anonymous-created-by-entities-test
  (testing "rebase should not leave entities with timestamps/created-by but without identity attrs"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)
          child-id (:db/id child1)
          page-id (:db/id (:block/page parent))]
      (with-redefs [db-sync/enqueue-local-tx!
                    (let [orig db-sync/enqueue-local-tx!]
                      (fn [repo tx-report]
                        (when-not (:rtc-tx? (:tx-meta tx-report))
                          (orig repo tx-report))))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            ;; Ensure the deleted block has the same created-by shape from production repros.
            (d/transact! conn [[:db/add child-id :logseq.property/created-by-ref page-id]])
            (outliner-core/delete-blocks! conn [(d/entity @conn child-id)] {})
            (is (seq (#'sync-apply/pending-txs test-repo)))
            (#'sync-apply/apply-remote-tx!
             test-repo
             nil
             [[:db/add (:db/id parent) :block/title "parent remote"]])
            (let [anonymous-ents (->> (d/datoms @conn :avet :logseq.property/created-by-ref)
                                      (keep (fn [datom]
                                              (let [ent (d/entity @conn (:e datom))]
                                                (when (and (nil? (:block/uuid ent))
                                                           (nil? (:db/ident ent))
                                                           (some? (:block/created-at ent))
                                                           (some? (:block/updated-at ent)))
                                                  (select-keys ent [:db/id :block/created-at :block/updated-at :logseq.property/created-by-ref]))))))
                  validation (db-validate/validate-local-db! @conn)]
              (is (empty? anonymous-ents) (str anonymous-ents))
              (is (empty? (non-recycle-validation-entities validation))
                  (str (:errors validation))))))))))

(deftest rebase-create-then-delete-does-not-leave-anonymous-entities-test
  (testing "create+delete before sync should not leave anonymous entities after rebase"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          page-id (:db/id (:block/page parent))]
      (with-redefs [db-sync/enqueue-local-tx!
                    (let [orig db-sync/enqueue-local-tx!]
                      (fn [repo tx-report]
                        (when-not (:rtc-tx? (:tx-meta tx-report))
                          (orig repo tx-report))))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (outliner-core/insert-blocks! conn [{:block/title "temp-rebase-case"}] parent {:sibling? false})
            (let [temp-block (db-test/find-block-by-content @conn "temp-rebase-case")
                  temp-id (:db/id temp-block)]
              (d/transact! conn [[:db/add temp-id :logseq.property/created-by-ref page-id]])
              (outliner-core/delete-blocks! conn [temp-block] {})
              (is (>= (count (#'sync-apply/pending-txs test-repo)) 2))
              (#'sync-apply/apply-remote-tx!
               test-repo
               nil
               [[:db/add (:db/id parent) :block/title "parent remote 2"]])
              (let [anonymous-ents (->> (d/datoms @conn :avet :block/created-at)
                                        (keep (fn [datom]
                                                (let [ent (d/entity @conn (:e datom))]
                                                  (when (and (nil? (:block/uuid ent))
                                                             (nil? (:db/ident ent))
                                                             (some? (:block/updated-at ent)))
                                                    (select-keys ent [:db/id :block/created-at :block/updated-at :logseq.property/created-by-ref]))))))
                    validation (db-validate/validate-local-db! @conn)]
                (is (empty? anonymous-ents) (str anonymous-ents))
                (is (empty? (non-recycle-validation-entities validation))
                    (str (:errors validation)))))))))))

(deftest apply-remote-txs-delete-parent-with-child-without-local-changes-test
  (testing "remote delete-blocks tx should retract descendant children on client"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "parent"
                             :build/children [{:block/title "child"}]}]}]})
          parent (db-test/find-block-by-content @conn "parent")
          child (db-test/find-block-by-content @conn "child")
          parent-uuid (:block/uuid parent)
          child-uuid (:block/uuid child)]
      (with-datascript-conns conn nil
        (fn []
          (#'sync-apply/apply-remote-txs!
           test-repo
           nil
           [{:tx-data [[:db/retractEntity [:block/uuid parent-uuid]]]}])
          (is (nil? (d/entity @conn [:block/uuid parent-uuid])))
          (is (nil? (d/entity @conn [:block/uuid child-uuid])))
          (let [validation (db-validate/validate-local-db! @conn)]
            (is (empty? (non-recycle-validation-entities validation))
                (str (:errors validation)))))))))

(deftest delete-expansion-includes-generated-property-value-children-test
  (testing "physical delete expansion includes generated property value children"
    (let [property-value-uuid (random-uuid)
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/delete-expansion {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "parent"
                             :build/properties
                             {:user.property/delete-expansion
                              {:build/property-value :block
                               :block/title "property value"
                               :block/uuid property-value-uuid
                               :build/keep-uuid? true
                               :build/children [{:block/title "nested property child"}]}}}]}]})
          parent (db-test/find-block-by-content @conn "parent")
          property-value (d/entity @conn [:block/uuid property-value-uuid])
          nested-child (db-test/find-block-by-content @conn "nested property child")
          root-retract [:db/retractEntity (:db/id parent)]
          generic-expanded (delete-blocks/expand-delete-blocks-tx
                            @conn [root-retract] {:outliner-op :delete-blocks})
          sync-expanded (#'sync-apply/expand-block-retracts-to-descendants
                         @conn [root-retract])
          property-value-retract [:db/retractEntity (:db/id property-value)]
          nested-child-retract [:db/retractEntity (:db/id nested-child)]
          sync-retracted-ids (->> sync-expanded
                                  (keep (fn [[op ref]]
                                          (when (= :db/retractEntity op)
                                            (:db/id (d/entity @conn ref)))))
                                  set)]
      (is (some? (:logseq.property/created-from-property property-value)))
      (is (empty? (:block/_parent parent)))
      (is (= [(:db/id property-value)]
             (mapv :db/id (:block/_raw-parent parent))))
      (is (some #{property-value-retract} generic-expanded))
      (is (some #{nested-child-retract} generic-expanded))
      (is (contains? sync-retracted-ids (:db/id property-value)))
      (is (contains? sync-retracted-ids (:db/id nested-child))))))

(deftest rebase-delete-expansion-keeps-children-moved-out-in-same-tx-test
  (testing "replaying a merge keeps the children it moves out of the retracted block"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "prev"}
                            {:block/title "merged"
                             :build/children [{:block/title "moved"
                                               :build/children [{:block/title "grandchild"}]}
                                              {:block/title "left behind"}]}]}]})
          uuid-of #(:block/uuid (db-test/find-block-by-content @conn %))
          [prev merged moved grandchild left-behind]
          (map uuid-of ["prev" "merged" "moved" "grandchild" "left behind"])
          tx-data [[:db/add [:block/uuid moved] :block/parent [:block/uuid prev]]
                   [:db/retractEntity [:block/uuid merged]]]
          expanded (#'sync-apply/expand-block-retracts-to-descendants @conn tx-data)
          retracted (->> expanded
                         (keep (fn [[op ref]]
                                 (when (= :db/retractEntity op)
                                   (second ref))))
                         set)]
      (is (= #{merged left-behind} retracted))
      (ldb/transact! conn expanded {:outliner-op :rebase
                                    :skip-validate-db? true})
      (is (nil? (d/entity @conn [:block/uuid merged])))
      (is (nil? (d/entity @conn [:block/uuid left-behind])))
      (is (= prev (-> (d/entity @conn [:block/uuid moved]) :block/parent :block/uuid)))
      (is (= moved (-> (d/entity @conn [:block/uuid grandchild]) :block/parent :block/uuid))))))

(deftest merge-delete-keeps-moved-children-on-server-and-other-clients-test
  (testing "merging a block into the previous one keeps the children it moves there everywhere"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "prev"}
                            {:block/title "merged"
                             :build/children [{:block/title "moved"
                                               :build/children [{:block/title "grandchild"}]}
                                              {:block/title "concurrent child"}]}]}]})
          client-ops-conn (new-client-ops-db)
          server-conn (d/conn-from-db @conn)
          server-sql (make-storage-sql)
          ;; The server's tx journal, which other clients pull.
          _ (#'sync-storage/listen-db-updates! server-sql server-conn)
          conn-b (d/conn-from-db @conn)
          uuid-of #(:block/uuid (db-test/find-block-by-content @conn %))
          [prev merged moved grandchild concurrent-child]
          (map uuid-of ["prev" "merged" "moved" "grandchild" "concurrent child"])
          concurrent-ref [:block/uuid concurrent-child]
          tree (fn [db]
                 {:merged (some? (d/entity db [:block/uuid merged]))
                  :concurrent-child (some? (d/entity db concurrent-ref))
                  :moved-parent (-> (d/entity db [:block/uuid moved]) :block/parent :block/uuid)
                  :grandchild-parent (-> (d/entity db [:block/uuid grandchild]) :block/parent :block/uuid)})
          expected {:merged false
                    :concurrent-child false
                    :moved-parent prev
                    :grandchild-parent moved}]
      ;; The concurrent child reached the server and client B before client A merged.
      (d/transact! conn [[:db/retractEntity concurrent-ref]])
      (is (some? (d/entity @conn-b concurrent-ref)))
      (with-datascript-conns conn client-ops-conn
        (fn []
          ;; The ops and label the editor uses for Backspace at the start of `merged`.
          (apply-ops! conn
                      [[:move-blocks [[moved] prev {:sibling? false}]]
                       [:delete-blocks [[merged] {}]]]
                      (assoc local-tx-meta :outliner-op :delete-blocks))
          (is (= expected (tree @conn)))
          (is (= [:delete-blocks] (mapv :outliner-op (sync-apply/pending-txs test-repo))))
          (upload-pending-and-assert-converged! conn server-conn)))
      (is (= expected (tree @server-conn)))
      (let [remote-txs (mapv (fn [{:keys [t tx outliner-op]}]
                               {:t t
                                :outliner-op outliner-op
                                :tx-data (sqlite-util/read-transit-str tx)})
                             (sync-storage/fetch-tx-since server-sql 0))]
        (.close server-sql)
        (is (some #{[:db/retractEntity concurrent-ref]} (mapcat :tx-data remote-txs)))
        (with-datascript-conns conn-b nil
          #(sync-apply/apply-remote-txs! test-repo nil remote-txs)))
      (is (= expected (tree @conn-b)))
      (is (= (sync-checksum/recompute-checksum @conn)
             (sync-checksum/recompute-checksum @conn-b))))))

(deftest apply-remote-txs-computes-remote-deletes-once-per-batch-test
  (testing "a large remote batch keeps delete filtering without repeatedly rescanning the pull"
    (let [{:keys [conn parent child2]} (setup-parent-child)
          parent-id (:db/id parent)
          child2-uuid (:block/uuid child2)
          delete-set-computations (atom 0)
          original-delete-set-fn (deref (var sync-apply/remote-txs-retract-entity-block-uuid-suffixes))
          remote-txs (conj (mapv (fn [index]
                                   {:tx-data [[:db/add parent-id
                                               :block/title
                                               (str "remote title " index)]]})
                                 (range 128))
                            {:tx-data [[:db/retractEntity [:block/uuid child2-uuid]]]})]
      (with-redefs [sync-apply/remote-txs-retract-entity-block-uuid-suffixes
                    (fn [txs]
                      (swap! delete-set-computations inc)
                      (original-delete-set-fn txs))]
        (with-datascript-conns conn nil
          (fn []
            (#'sync-apply/apply-remote-txs! test-repo nil remote-txs)
            (is (= 1 @delete-set-computations))
            (is (= "remote title 127"
                   (:block/title (d/entity @conn parent-id))))
            (is (nil? (d/entity @conn [:block/uuid child2-uuid])))))))))

(deftest apply-remote-txs-skips-block-ref-filters-when-txs-have-no-block-uuid-refs-test
  (testing "plain remote title updates avoid block-ref filters"
    (let [{:keys [conn parent]} (setup-parent-child)
          parent-id (:db/id parent)
          stale-deleted-ref-filter-computations (atom 0)
          missing-ref-filter-computations (atom 0)
          original-stale-deleted-ref-filter-fn (deref (var sync-apply/drop-stale-deleted-block-ref-ops))
          original-missing-ref-filter-fn (deref (var sync-apply/drop-missing-block-ref-ops))
          remote-txs (mapv (fn [index]
                             {:tx-data [[:db/add parent-id
                                         :block/title
                                         (str "remote title " index)]]})
                           (range 128))]
      (with-redefs [sync-apply/drop-stale-deleted-block-ref-ops
                    (fn [db deleted-block-uuids tx-data]
                      (swap! stale-deleted-ref-filter-computations inc)
                      (original-stale-deleted-ref-filter-fn db deleted-block-uuids tx-data))
                    sync-apply/drop-missing-block-ref-ops
                    (fn [db tx-data]
                      (swap! missing-ref-filter-computations inc)
                      (original-missing-ref-filter-fn db tx-data))]
        (with-datascript-conns conn nil
          (fn []
            (#'sync-apply/apply-remote-txs! test-repo nil remote-txs)
            (is (zero? @stale-deleted-ref-filter-computations))
            (is (zero? @missing-ref-filter-computations))
            (is (= "remote title 127"
                   (:block/title (d/entity @conn parent-id))))))))))

(deftest apply-remote-txs-keeps-refs-to-block-recreated-after-earlier-delete-test
  (testing "a later remote tx can recreate a block uuid deleted earlier in the same batch"
    (let [{:keys [conn parent child2]} (setup-parent-child)
          child2-uuid (:block/uuid child2)
          parent-uuid (:block/uuid parent)
          page-uuid (:block/uuid (:block/page parent))
          recreated-child-uuid (random-uuid)
          now (.now js/Date)]
      (with-datascript-conns conn nil
        (fn []
          (#'sync-apply/apply-remote-txs!
           test-repo
           nil
           [{:tx-data [[:db/retractEntity [:block/uuid child2-uuid]]]}
            {:tx-data [[:db/add -1 :block/uuid child2-uuid]
                       [:db/add -1 :block/title "child 2 recreated"]
                       [:db/add -1 :block/parent [:block/uuid parent-uuid]]
                       [:db/add -1 :block/page [:block/uuid page-uuid]]
                       [:db/add -1 :block/order "b2"]
                       [:db/add -1 :block/created-at now]
                       [:db/add -1 :block/updated-at now]
                       [:db/add -2 :block/uuid recreated-child-uuid]
                       [:db/add -2 :block/title "child 2 descendant"]
                       [:db/add -2 :block/parent [:block/uuid child2-uuid]]
                       [:db/add -2 :block/page [:block/uuid page-uuid]]
                       [:db/add -2 :block/order "b2a"]
                       [:db/add -2 :block/created-at now]
                       [:db/add -2 :block/updated-at now]]}])
          (let [recreated-child2 (d/entity @conn [:block/uuid child2-uuid])
                descendant (d/entity @conn [:block/uuid recreated-child-uuid])]
            (is (= "child 2 recreated" (:block/title recreated-child2)))
            (is (= "child 2 descendant" (:block/title descendant)))
            (is (= child2-uuid (:block/uuid (:block/parent descendant))))))))))

(deftest apply-remote-txs-local-fallback-delete-parent-retracts-remote-child-test
  (testing "rebasing a fallback local retractEntity deletes remote children inserted while the local tx was reversed"
    (async done
      (let [conn (db-test/create-conn-with-blocks
                  {:pages-and-blocks
                   [{:page {:block/title "page 1"}
                     :blocks [{:block/title "parent"}]}]})
            client-ops-conn (new-client-ops-db)
            parent (db-test/find-block-by-content @conn "parent")
            parent-uuid (:block/uuid parent)
            page-uuid (:block/uuid (:block/page parent))
            child-uuid (random-uuid)
            now (.now js/Date)
            remote-tx {:tx-data [[:db/add -1 :block/uuid child-uuid]
                                 [:db/add -1 :block/title "remote child"]
                                 [:db/add -1 :block/parent [:block/uuid parent-uuid]]
                                 [:db/add -1 :block/page [:block/uuid page-uuid]]
                                 [:db/add -1 :block/order "Zz"]
                                 [:db/add -1 :block/created-at now]
                                 [:db/add -1 :block/updated-at now]]}]
        (-> (with-datascript-conns
              conn client-ops-conn
              (fn []
                (ldb/transact! conn
                               [[:db/retractEntity [:block/uuid parent-uuid]]]
                               {:local-tx? true
                                :outliner-op :batch-remove-property})
                (is (= 1 (count (#'sync-apply/pending-txs test-repo))))
                (p/let [_ (#'sync-apply/apply-remote-txs!
                           test-repo
                           (test-sync-client)
                           [remote-tx])
                        _ (p/delay remote-apply-test-settle-ms)]
                  (is (nil? (d/entity @conn [:block/uuid parent-uuid])))
                  (is (nil? (d/entity @conn [:block/uuid child-uuid])))
                  (let [validation (db-validate/validate-local-db! @conn)]
                    (is (empty? (non-recycle-validation-entities validation))
                        (str (:errors validation)))))))
            (.catch (fn [error]
                      (is false (str error))))
            (.finally done))))))

(deftest apply-remote-txs-rechecks-local-txs-when-local-delete-races-temp-snapshot-test
  (testing "remote apply uses a consistent pending-tx and DB snapshot when a local delete races the temp snapshot"
    (async done
      (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
            child1-uuid (:block/uuid child1)
            child2-id (:db/id child2)
            order-before (:block/order child1)
            original-batch-transact-with-temp-conn! ldb/batch-transact-with-temp-conn!
            injected-delete? (atom false)]
        (-> (with-datascript-conns
              conn client-ops-conn
              (fn []
                (d/transact! conn [[:db/add child2-id :block/title "unrelated local edit"]])
                (is (= 1 (count (#'sync-apply/pending-txs test-repo))))
                (let [result (with-redefs [ldb/batch-transact-with-temp-conn!
                                           (fn [conn' tx-meta batch-tx-fn & opts]
                                             (when (and (:with-local-changes? tx-meta)
                                                        (not @injected-delete?))
                                               (reset! injected-delete? true)
                                               (outliner-core/delete-blocks!
                                                conn
                                                [(d/entity @conn [:block/uuid child1-uuid])]
                                                {}))
                                             (apply original-batch-transact-with-temp-conn!
                                                    conn' tx-meta batch-tx-fn opts))]
                               (#'sync-apply/apply-remote-txs!
                                test-repo
                                (test-sync-client)
                                [{:tx-data [[:db/retract [:block/uuid child1-uuid] :block/order order-before]
                                            [:db/add [:block/uuid child1-uuid] :block/order "a1"]]}]))]
                  (p/let [_ result
                          _ (p/delay remote-apply-test-settle-ms)]
                    (is @injected-delete?)
                    (is (nil? (d/entity @conn [:block/uuid child1-uuid])))
                    (let [validation (db-validate/validate-local-db! @conn)]
                      (is (empty? (non-recycle-validation-entities validation))
                          (str (:errors validation))))))))
            (.catch (fn [error]
                      (is false (str error))))
            (.finally done))))))

(deftest apply-remote-txs-rechecks-local-txs-when-local-delete-races-temp-commit-test
  (testing "remote apply does not commit a temp result over local txs added after its pending snapshot"
    (async done
      (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
            child1-uuid (:block/uuid child1)
            child2-id (:db/id child2)
            order-before (:block/order child1)
            original-batch-transact-with-temp-conn! ldb/batch-transact-with-temp-conn!
            injected-delete? (atom false)]
        (-> (with-datascript-conns
              conn client-ops-conn
              (fn []
                (d/transact! conn [[:db/add child2-id :block/title "unrelated local edit"]])
                (is (= 1 (count (#'sync-apply/pending-txs test-repo))))
                (js/Promise.resolve
                 (p/with-redefs [ldb/batch-transact-with-temp-conn!
                                 (fn [conn' tx-meta batch-tx-fn & opts]
                                   (let [opts-map (if (and (= 1 (count opts))
                                                           (map? (first opts)))
                                                    (first opts)
                                                    (apply hash-map opts))
                                         before-commit (:before-commit opts-map)
                                         opts-map' (assoc opts-map
                                                          :before-commit
                                                          (fn []
                                                            (when (and (:with-local-changes? tx-meta)
                                                                       (not @injected-delete?))
                                                              (reset! injected-delete? true)
                                                              (outliner-core/delete-blocks!
                                                               conn
                                                               [(d/entity @conn [:block/uuid child1-uuid])]
                                                               {}))
                                                            (when before-commit
                                                              (before-commit))))]
                                     (apply original-batch-transact-with-temp-conn!
                                            conn' tx-meta batch-tx-fn [opts-map'])))]
                   (p/let [_ (#'sync-apply/apply-remote-txs!
                              test-repo
                              (test-sync-client)
                              [{:tx-data [[:db/retract [:block/uuid child1-uuid] :block/order order-before]
                                          [:db/add [:block/uuid child1-uuid] :block/order "b2"]]}])
                           _ (p/delay remote-apply-test-settle-ms)]
                    (is @injected-delete?)
                    (is (nil? (d/entity @conn [:block/uuid child1-uuid])))
                    (let [validation (db-validate/validate-local-db! @conn)]
                      (is (empty? (non-recycle-validation-entities validation))
                          (str (:errors validation)))))))))
            (.catch (fn [error]
                      (is false (str error))))
            (.finally done))))))

(deftest apply-remote-txs-rechecks-local-txs-when-local-edit-races-without-local-batch-test
  (testing "remote apply without initial local changes must not batch a racing local tx into the remote checksum"
    (async done
      (let [{:keys [conn client-ops-conn parent child1]} (mark-graph-remote! (setup-parent-child))
            child1-uuid (:block/uuid child1)
            local-child-uuid (random-uuid)
            original-batch-transact! ldb/batch-transact!
            original-batch-transact-with-temp-conn! ldb/batch-transact-with-temp-conn!
            injected-edit? (atom false)
            inject-local-edit! (fn []
                                 (when-not @injected-edit?
                                   (reset! injected-edit? true)
                                   (outliner-core/insert-blocks!
                                    conn
                                    [{:block/uuid local-child-uuid
                                      :block/title "concurrent local child"}]
                                    parent
                                    {:sibling? false
                                     :bottom? true
                                     :keep-uuid? true})))]
        (-> (with-datascript-conns
              conn client-ops-conn
              (fn []
                (client-op/update-local-checksum test-repo (sync-checksum/recompute-checksum @conn) (:max-tx @conn))
                (db-listener/listen-db-changes! test-repo conn :handler-keys [:checksum-test])
                (js/Promise.resolve
                 (p/with-redefs [ldb/batch-transact!
                                 (fn [conn' tx-meta batch-tx-fn & opts]
                                   (if (:without-local-changes? tx-meta)
                                     (let [db-before @conn'
                                           *tx-data (atom [])]
                                       (d/listen! conn' ::without-local-batch-race
                                                  (fn [{:keys [tx-data]}]
                                                    (swap! *tx-data into tx-data)))
                                       (try
                                         (inject-local-edit!)
                                         (swap! conn' assoc :skip-store? true :batch-tx? true)
                                         (batch-tx-fn conn')
                                         (d/unlisten! conn' ::without-local-batch-race)
                                         (swap! conn' dissoc :skip-store? :batch-tx?)
                                         (let [tx-report {:db-before db-before
                                                          :db-after @conn'
                                                          :tx-meta (assoc tx-meta :batch-final-tx-report? true)
                                                          :tx-data @*tx-data}]
                                           (dc/run-callbacks conn' tx-report)
                                           tx-report)
                                         (catch :default error
                                           (reset! conn' db-before)
                                           (throw error))
                                         (finally
                                           (d/unlisten! conn' ::without-local-batch-race)
                                           (swap! conn' dissoc :skip-store? :batch-tx?)
                                           (reset! *tx-data nil))))
                                     (apply original-batch-transact! conn' tx-meta batch-tx-fn opts)))
                                 ldb/batch-transact-with-temp-conn!
                                 (fn [conn' tx-meta batch-tx-fn & opts]
                                   (apply original-batch-transact-with-temp-conn!
                                          conn'
                                          tx-meta
                                          (fn [temp-conn & batch-args]
                                            (when (:without-local-changes? tx-meta)
                                              (inject-local-edit!))
                                            (apply batch-tx-fn temp-conn batch-args))
                                          opts))]
                   (p/let [_ (#'sync-apply/apply-remote-txs!
                              test-repo
                              (test-sync-client)
                              [{:tx-data [[:db/add [:block/uuid child1-uuid]
                                           :block/title
                                           "remote edit after local race"]]}])
                           _ (p/delay remote-apply-test-settle-ms)]
                     (is @injected-edit?)
                     (is (= "remote edit after local race"
                            (:block/title (d/entity @conn [:block/uuid child1-uuid]))))
                     (is (= (sync-checksum/recompute-checksum @conn)
                            (client-op/get-local-checksum test-repo))))))))
            (.catch (fn [error]
                      (is false (str error))))
            (.finally (fn []
                        (d/unlisten! conn :frontend.worker.db-listener/listen-db-changes!)
                        (done))))))))

(deftest apply-remote-txs-delays-retry-when-local-txs-keep-changing-test
  (testing "remote apply waits for a stable pending-tx snapshot instead of reporting failure"
    (async done
      (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
            child1-uuid (:block/uuid child1)
            child2-id (:db/id child2)
            order-before (:block/order child1)
            original-batch-transact-with-temp-conn! ldb/batch-transact-with-temp-conn!
            drift-count (atom 0)]
        (-> (with-datascript-conns
              conn client-ops-conn
              (fn []
                (d/transact! conn [[:db/add child2-id :block/title "unrelated local edit"]])
                (is (= 1 (count (#'sync-apply/pending-txs test-repo))))
                (js/Promise.resolve
                 (p/with-redefs [ldb/batch-transact-with-temp-conn!
                                 (fn [conn' tx-meta batch-tx-fn & opts]
                                   (let [opts-map (if (and (= 1 (count opts))
                                                           (map? (first opts)))
                                                    (first opts)
                                                    (apply hash-map opts))
                                         before-commit (:before-commit opts-map)
                                         opts-map' (assoc opts-map
                                                          :before-commit
                                                          (fn []
                                                            (when (and (:with-local-changes? tx-meta)
                                                                       (< @drift-count 4))
                                                              (swap! drift-count inc)
                                                              (d/transact!
                                                               conn
                                                               [[:db/add child2-id :block/title
                                                                 (str "drift " @drift-count)]]))
                                                            (when before-commit
                                                              (before-commit))))]
                                     (apply original-batch-transact-with-temp-conn!
                                            conn' tx-meta batch-tx-fn [opts-map'])))]
                   (p/let [_ (#'sync-apply/apply-remote-txs!
                              test-repo
                              (test-sync-client)
                              [{:tx-data [[:db/retract [:block/uuid child1-uuid] :block/order order-before]
                                          [:db/add [:block/uuid child1-uuid] :block/order "a1"]]}])
                           _ (p/delay remote-apply-test-settle-ms)]
                     (is (= 4 @drift-count))
                     (is (= "a1"
                            (:block/order (d/entity @conn [:block/uuid child1-uuid]))))
                     (is (= 5 (count (#'sync-apply/pending-txs test-repo))))
                     (let [validation (db-validate/validate-local-db! @conn)]
                       (is (empty? (non-recycle-validation-entities validation))
                           (str (:errors validation)))))))))
            (.catch (fn [error]
                      (is false (str error))))
            (.finally done))))))

(deftest apply-remote-txs-retries-snapshot-drift-even-if-pending-list-stabilizes-test
  (testing "a before-commit drift signal should retry even if the pending queue changes again before catch"
    (async done
      (let [{:keys [conn client-ops-conn child1 child2]} (setup-parent-child)
            child1-uuid (:block/uuid child1)
            child2-id (:db/id child2)
            original-batch-transact-with-temp-conn! ldb/batch-transact-with-temp-conn!
            injected-and-acked? (atom false)]
        (-> (with-datascript-conns
              conn client-ops-conn
              (fn []
                (d/transact! conn [[:db/add child2-id :block/title "unrelated local edit"]])
                (is (= 1 (count (#'sync-apply/pending-txs test-repo))))
                (js/Promise.resolve
                 (p/with-redefs [ldb/batch-transact-with-temp-conn!
                                 (fn [conn' tx-meta batch-tx-fn & opts]
                                   (let [opts-map (if (and (= 1 (count opts))
                                                           (map? (first opts)))
                                                    (first opts)
                                                    (apply hash-map opts))
                                         before-commit (:before-commit opts-map)
                                         opts-map' (assoc opts-map
                                                          :before-commit
                                                          (fn []
                                                            (if (and (:with-local-changes? tx-meta)
                                                                     (not @injected-and-acked?))
                                                              (do
                                                                (reset! injected-and-acked? true)
                                                                (d/transact!
                                                                 conn
                                                                 [[:db/add child2-id :block/title
                                                                   "concurrent already acked edit"]])
                                                                (let [concurrent-tx-id (:tx-id (last (#'sync-apply/pending-txs test-repo)))]
                                                                  (try
                                                                    (when before-commit
                                                                      (before-commit))
                                                                    (catch :default error
                                                                      (#'sync-apply/mark-pending-txs-false!
                                                                       test-repo
                                                                       [concurrent-tx-id])
                                                                      (throw error)))))
                                                              (when before-commit
                                                                (before-commit)))))]
                                     (apply original-batch-transact-with-temp-conn!
                                            conn' tx-meta batch-tx-fn [opts-map'])))]
                   (p/let [_ (#'sync-apply/apply-remote-txs!
                              test-repo
                              (test-sync-client)
                              [{:tx-data [[:db/add [:block/uuid child1-uuid]
                                           :block/title
                                           "remote title after stable retry"]]}])
                           _ (p/delay remote-apply-test-settle-ms)]
                     (is @injected-and-acked?)
                     (is (= "remote title after stable retry"
                            (:block/title (d/entity @conn [:block/uuid child1-uuid]))))
                     (is (= 1 (count (#'sync-apply/pending-txs test-repo))))
                     (let [validation (db-validate/validate-local-db! @conn)]
                       (is (empty? (non-recycle-validation-entities validation))
                           (str (:errors validation)))))))))
            (.catch (fn [error]
                      (is false (str error))))
            (.finally done))))))

(deftest rebase-persisted-row-contains-forward-and-inverse-outliner-ops-test
  (testing "rebased pending tx should always persist both forward and inverse outliner ops"
    (let [{:keys [conn client-ops-conn parent child1]} (setup-parent-child)
          tx-id-holder (atom nil)]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-core/delete-blocks! conn [child1] {})
          (let [pending-before (first (#'sync-apply/pending-txs test-repo))
                tx-id (:tx-id pending-before)]
            (reset! tx-id-holder tx-id)
            (is (seq (:forward-outliner-ops pending-before)))
            (is (seq (:inverse-outliner-ops pending-before))))

          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/add (:db/id parent) :block/title "parent remote"]])

          (let [pending-after (#'sync-apply/pending-tx-by-id test-repo @tx-id-holder)]
            (is (some? pending-after))
            (is (= :rebase (:outliner-op pending-after)))
            (is (seq (:forward-outliner-ops pending-after)))
            (is (seq (:inverse-outliner-ops pending-after)))))))))

(deftest apply-remote-txs-rebases-create-delete-page-as-recycled-test
  (testing "local create-page then delete-page should stay recycled after remote rebase"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "remote page"}}]})
          client-ops-conn (new-client-ops-db)
          page-uuid (random-uuid)
          remote-page (ldb/get-page @conn "remote page")]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (outliner-page/create! conn "local recycled page" {:uuid page-uuid})
          (outliner-page/delete! conn page-uuid {})
          (is (true? (ldb/recycled? (d/entity @conn [:block/uuid page-uuid]))))
          (is (= 2 (count (#'sync-apply/pending-txs test-repo))))

          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/add (:db/id remote-page) :block/title "remote page updated"]])

          (let [page (d/entity @conn [:block/uuid page-uuid])]
            (is (some? page))
            (is (true? (ldb/recycled? page)))
            (is (some? (:block/parent page)))
            (is (some? (:logseq.property/deleted-at page)))
            (is (= (:db/id page)
                   (:db/id (:logseq.property.recycle/original-page page))))))))))

(deftest legacy-rebase-row-with-missing-history-ops-gets-persisted-with-both-ops-test
  (testing "legacy pending :rebase rows can persist with empty forward/inverse history ops"
    (let [{:keys [conn client-ops-conn parent]} (setup-parent-child)
          tx-id (random-uuid)
          parent-uuid (:block/uuid parent)
          parent-title (:block/title parent)
          remote-title "parent remote refresh"]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (seed-client-op-txs!
           test-repo
           [{:db-sync/tx-id tx-id
             :db-sync/pending? true
             :db-sync/created-at 1000
             :db-sync/outliner-op :rebase
             :db-sync/normalized-tx-data
             [[:db/add [:block/uuid parent-uuid] :block/title "legacy local title"]]
             :db-sync/reversed-tx-data
             [[:db/add [:block/uuid parent-uuid] :block/title parent-title]]}])
          (#'sync-apply/apply-remote-tx!
           test-repo
           nil
           [[:db/add [:block/uuid parent-uuid] :block/title remote-title]])
          (let [pending-after (#'sync-apply/pending-tx-by-id test-repo tx-id)]
            (is (some? pending-after))
            (is (= :rebase (:outliner-op pending-after)))
            (is (vector? (:forward-outliner-ops pending-after)))
            (is (vector? (:inverse-outliner-ops pending-after)))))))))

(deftest offload-large-title-test
  (testing "large titles are offloaded to object storage with placeholder"
    (async done
           (let [large-title (apply str (repeat 5000 "a"))
                 tx-data [[:db/add 1 :block/title large-title]]
                 upload-calls (atom [])
                 upload-fn (fn [_repo _graph-id title _aes-key]
                             (swap! upload-calls conj title)
                             (p/resolved {:asset-uuid "title-1"
                                          :asset-type "txt"}))]
             (-> (p/let [result (sync-large-title/offload-large-titles
                                 tx-data
                                 {:repo test-repo
                                  :graph-id "graph-1"
                                  :upload-fn upload-fn
                                  :aes-key nil})]
                   (is (= [large-title] @upload-calls))
                   (is (= [[:db/add 1 :block/title ""]
                           [:db/add 1 :logseq.property.sync/large-title-object
                            {:asset-uuid "title-1"
                             :asset-type "txt"}]]
                          result)))
                 (p/catch (fn [e]
                            (is false (str e))))
                 (p/finally done))))))

(deftest offload-small-title-test
  (testing "small titles are not offloaded"
    (async done
           (let [tx-data [[:db/add 1 :block/title "short"]]
                 upload-fn (fn [_repo _graph-id _title _aes-key]
                             (p/rejected (ex-info "unexpected upload" {})))]
             (-> (p/let [result (sync-large-title/offload-large-titles
                                 tx-data
                                 {:repo test-repo
                                  :graph-id "graph-1"
                                  :upload-fn upload-fn
                                  :aes-key nil})]
                   (is (= tx-data result)))
                 (p/catch (fn [e]
                            (is false (str e))))
                 (p/finally done))))))

(deftest offload-large-title-preserves-map-form-tx-items-test
  (testing "map-form tx items from built-in repair should not crash upload preparation"
    (async done
           (let [tx-data [{:db/ident :logseq.class/Comments
                           :block/uuid #uuid "00000002-2556-9161-5000-000000000000"
                           :block/title "Comments"}
                          [:db/add [:block/uuid #uuid "00000002-2556-9161-5000-000000000000"]
                           :block/title "Comments"]]
                 upload-fn (fn [_repo _graph-id _title _aes-key]
                             (p/rejected (ex-info "unexpected upload" {})))]
             (-> (p/let [result (sync-large-title/offload-large-titles
                                 tx-data
                                 {:repo test-repo
                                  :graph-id "graph-1"
                                  :upload-fn upload-fn
                                  :aes-key nil})]
                   (is (= tx-data result)))
                 (p/catch (fn [e]
                            (is false (str e))))
                 (p/finally done))))))

(deftest offload-large-title-datoms-drops-stale-object-for-same-entity-test
  (testing "snapshot upload should not keep an old large-title object when offloading the same entity title"
    (async done
           (let [large-title (apply str (repeat 5000 "a"))
                 old-obj {:asset-uuid "old-title" :asset-type "txt"}
                 other-obj {:asset-uuid "other-title" :asset-type "txt"}
                 new-obj {:asset-uuid "new-title" :asset-type "txt"}
                 datoms [{:e 1 :a :block/title :v large-title}
                         {:e 1 :a :logseq.property.sync/large-title-object :v old-obj}
                         {:e 2 :a :logseq.property.sync/large-title-object :v other-obj}]
                 upload-calls (atom [])
                 upload-fn (fn [_repo _graph-id title _aes-key]
                             (swap! upload-calls conj title)
                             (p/resolved new-obj))]
             (-> (p/let [result (sync-large-title/offload-large-titles-in-datoms-batch
                                 test-repo "graph-1" datoms nil upload-fn)]
                   (is (= [large-title] @upload-calls))
                   (is (= [{:e 1 :a :block/title :v ""}
                           {:e 1 :a :logseq.property.sync/large-title-object :v new-obj}
                           {:e 2 :a :logseq.property.sync/large-title-object :v other-obj}]
                          result)))
                 (p/catch (fn [e]
                            (is false (str e))))
                 (p/finally done))))))

(deftest offload-large-title-datoms-drops-stale-object-from-known-offload-set-test
  (testing "snapshot upload drops stale large-title objects even when title and object are in different batches"
    (async done
           (let [old-obj {:asset-uuid "old-title" :asset-type "txt"}
                 other-obj {:asset-uuid "other-title" :asset-type "txt"}
                 datoms [{:e 1 :a :logseq.property.sync/large-title-object :v old-obj}
                         {:e 2 :a :logseq.property.sync/large-title-object :v other-obj}]
                 upload-fn (fn [_repo _graph-id _title _aes-key]
                             (p/rejected (ex-info "unexpected upload" {})))]
             (-> (p/let [result (sync-large-title/offload-large-titles-in-datoms-batch
                                 test-repo "graph-1" datoms nil upload-fn #{1})]
                   (is (= [{:e 2 :a :logseq.property.sync/large-title-object :v other-obj}]
                          result)))
                 (p/catch (fn [e]
                            (is false (str e))))
                 (p/finally done))))))

(deftest upload-preparation-processes-datoms-in-batches-test
  (testing "upload preparation should stream work batch by batch instead of sending the full graph at once"
    (async done
           (let [datoms [{:e 1 :a :block/title :v "a"}
                         {:e 2 :a :block/title :v "b"}
                         {:e 3 :a :block/title :v "c"}
                         {:e 4 :a :block/title :v "d"}
                         {:e 5 :a :block/title :v "e"}]
                 seen-batches (atom [])
                 progress-calls (atom [])]
             (-> (p/let [_ (sync-large-title/process-upload-datoms-in-batches!
                            datoms
                            {:batch-size 2
                             :process-batch-f (fn [batch]
                                                (swap! seen-batches conj (mapv :e batch))
                                                (p/resolved nil))
                             :progress-f (fn [processed total]
                                           (swap! progress-calls conj [processed total]))})]
                   (is (= [[1 2] [3 4] [5]] @seen-batches))
                   (is (= [[2 5] [4 5] [5 5]] @progress-calls)))
                 (p/finally done))))))

(deftest create-temp-sqlite-db-uses-opfs-pool-test
  (testing "temp upload db should use an OPFS-backed sqlite db instead of :memory:"
    (async done
           (let [sqlite-prev @worker-state/*sqlite
                 platform-prev (try
                                 (platform/current)
                                 (catch :default _ nil))
                 sqlite #js {:sqlite? true}
                 pool #js {:pool? true}
                 opened-opts (atom [])
                 installed-pools (atom [])
                 test-platform {:env {:runtime :node
                                      :owner-source :test}
                                :storage {:install-temp-pool (fn [sqlite* pool-name]
                                                               (swap! installed-pools conj {:sqlite sqlite*
                                                                                            :pool-name pool-name})
                                                               pool)
                                          :resolve-db-path (fn [repo _pool suffix]
                                                             (str "/tmp/" repo suffix))
                                          :remove-vfs! (fn [_pool] nil)}
                                :kv {:get (fn [_] nil)
                                     :set! (fn [_ _] nil)}
                                :broadcast {:post-message! (fn [_ _] nil)}
                                :websocket {:connect (fn [_] nil)}
                                :crypto {}
                                :timers {}
                                :sqlite {:init! (fn [] nil)
                                         :open-db (fn [opts]
                                                    (swap! opened-opts conj opts)
                                                    #js {:close (fn [] nil)
                                                         :exec (fn [& _] nil)})}}]
             (platform/set-platform! test-platform)
             (reset! worker-state/*sqlite sqlite)
             (-> (p/let [{:keys [db path]} (sync-temp-sqlite/<create-temp-sqlite-db!)]
                   (is (some? db))
                   (is (= [{:sqlite sqlite
                            :pool-name sync-temp-sqlite/upload-temp-pool-name}]
                          @installed-pools))
                   (is (= [{:sqlite sqlite
                            :pool pool
                            :path path
                            :mode "c"}]
                          @opened-opts))
                   (is (string/includes? path "upload-"))
                   (is (string/ends-with? path ".sqlite")))
                 (p/catch (fn [e]
                            (is false (str e))))
                 (p/finally (fn []
                              (reset! worker-state/*sqlite sqlite-prev)
                              (when platform-prev
                                (platform/set-platform! platform-prev))
                              (done))))))))

(deftest upload-large-title-encrypts-transit-payload-test
  (testing "encrypted large title uploads transit-encoded payload"
    (async done
           (let [title (apply str (repeat 5000 "a"))
                 captured-body (atom nil)
                 fetch-prev js/fetch
                 config-prev @worker-state/*db-sync-config]
             (set! js/fetch
                   (fn [_url opts]
                     (reset! captured-body (.-body opts))
                     (js/Promise.resolve #js {:ok true})))
             (reset! worker-state/*db-sync-config {:http-base "https://example.com"})
             (-> (p/let [aes-key (crypt/<generate-aes-key)
                         _ (sync-large-title/upload-large-title!
                            {:repo test-repo
                             :graph-id "graph-1"
                             :title title
                             :aes-key aes-key
                             :http-base "https://example.com"
                             :fail-fast-f db-sync/fail-fast
                             :encrypt-text-value-f sync-crypt/<encrypt-text-value})
                         body @captured-body]
                   (is (instance? js/Uint8Array body))
                   (let [payload-str (.decode (js/TextDecoder.) body)]
                     (p/let [title' (sync-crypt/<decrypt-text-value aes-key payload-str)]
                       (is (= title title')))))
                 (p/finally
                   (fn []
                     (set! js/fetch fetch-prev)
                     (reset! worker-state/*db-sync-config config-prev)
                     (done))))))))

(deftest ^:fix-me download-large-title-decrypts-transit-payload-test
  (testing "encrypted large title downloads transit-encoded payload"
    (async done
           (let [title (apply str (repeat 5000 "b"))
                 fetch-prev js/fetch
                 config-prev @worker-state/*db-sync-config]
             (reset! worker-state/*db-sync-config {:http-base "https://example.com"})
             (-> (p/let [aes-key (crypt/<generate-aes-key)
                         payload-str (sync-crypt/<encrypt-text-value aes-key title)
                         payload-bytes (.encode (js/TextEncoder.) payload-str)]
                   (set! js/fetch
                         (fn [_url _opts]
                           (js/Promise.resolve
                            #js {:ok true
                                 :arrayBuffer (fn [] (js/Promise.resolve (.-buffer payload-bytes)))})))
                   (p/let [result (sync-large-title/download-large-title!
                                   {:repo test-repo
                                    :graph-id "graph-1"
                                    :obj {:asset-uuid "title-1" :asset-type "txt"}
                                    :aes-key aes-key
                                    :http-base "https://example.com"
                                    :fail-fast-f db-sync/fail-fast
                                    :decrypt-text-value-f sync-crypt/<decrypt-text-value})]
                     (is (= title result))))
                 (p/catch (fn [e]
                            (is false (str "unexpected error " e))))
                 (p/finally
                   (fn []
                     (set! js/fetch fetch-prev)
                     (reset! worker-state/*db-sync-config config-prev)
                     (done))))))))

(deftest hello-restores-denied-titles-after-the-pull-cursor-advances
  (async done
         (let [names (mapv #(str "block-" %) (range 12))
               conn (db-test/create-conn-with-blocks
                     {:pages-and-blocks [{:page {:block/title "titles"}
                                          :blocks (mapv #(hash-map :block/title %) names)}]})
               ids (mapv #(:db/id (db-test/find-block-by-content @conn %)) names)
               tx (mapcat (fn [eid]
                            [[:db/add eid :block/title ""]
                             [:db/add eid sync-large-title/large-title-object-attr
                              (sync-large-title/large-title-object (str eid) "txt")]])
                          ids)
               client {:repo test-repo :graph-id (str (random-uuid))
                       :asset-queue (atom (p/resolved nil)) :inflight (atom [])
                       :online-users (atom []) :ws-state (atom :open)}
               token (atom "expired")
               calls (atom [])
               receive! #(sync-handle-message/handle-message! test-repo client (js/JSON.stringify (clj->js %)))
               hello! (fn [] (receive! {:type "hello" :t 2}) @(:asset-queue client))
               old-fetch js/fetch
               latest @db-sync/*repo->latest-remote-tx]
           (set! js/fetch (fn [_ _]
                            (swap! calls conj @token)
                            (p/resolved
                             (if (= "expired" @token)
                               #js {:ok false :status 403}
                               #js {:ok true :status 200 :arrayBuffer (fn [] (.encode (js/TextEncoder.) "restored"))}))))
           (-> (with-datascript-conns
                 conn (new-client-ops-db)
                 (fn []
                   (p/with-redefs [worker-state/*db-sync-client (atom client)
                                   worker-state/*db-sync-config (atom {:http-base "https://sync.example.test"})
                                   worker-state/get-id-token (fn [] @token)
                                   sync-apply/enqueue-flush-pending! (fn [& _] nil)]
                     (p/let [_ (receive! {:type "pull/ok" :t 2
                                         :txs [{:t 2 :tx (sqlite-util/write-transit-str (vec tx))}]})
                             _ (is (= 2 (client-op/get-local-tx test-repo)))
                             _ (is (<= 1 (count @calls) 10))
                             sent (count @calls)
                             _ (hello!)
                             _ (is (= sent (count @calls)))
                             _ (d/transact! conn [[:db/add (first ids) :block/title "edited locally"]])
                             _ (reset! token "renewed")
                             _ (hello!)
                             _ (hello!)]
                       (is (= 11 (count (filter #{"renewed"} @calls))))
                       (is (= (cons "edited locally" (repeat 11 "restored"))
                              (map #(:block/title (d/entity @conn %)) ids)))
                       (is (= 2 (client-op/get-local-tx test-repo)))))))
               (p/catch (fn [e] (is false (str e))))
               (p/finally (fn []
                            (set! js/fetch old-fetch)
                            (reset! db-sync/*repo->latest-remote-tx latest)
                            (done)))))))

(deftest rehydrate-large-title-test
  (testing "rehydrate fills empty title from object storage"
    (async done
           (let [conn (db-test/create-conn-with-blocks
                       {:pages-and-blocks
                        [{:page {:block/title "rehydrate-page"}
                          :blocks [{:block/title "rehydrate-block"}]}]})
                 block (db-test/find-block-by-content @conn "rehydrate-block")
                 block-id (:db/id block)
                 tx-data [[:db/add block-id :block/title ""]
                          [:db/add block-id :logseq.property.sync/large-title-object
                           {:asset-uuid "title-1" :asset-type "txt"}]]
                 download-calls (atom [])
                 download-fn (fn [_repo _graph-id obj _aes-key]
                               (swap! download-calls conj obj)
                               (p/resolved "rehydrated-title"))]
             (with-datascript-conns conn nil
               (fn []
                 (d/transact! conn tx-data)
                 (is (some? (worker-state/get-datascript-conn test-repo)))
                 (let [obj-datoms (filter #(= :logseq.property.sync/large-title-object (:a %))
                                          (d/datoms @conn :eavt))
                       obj (some-> obj-datoms first :v)]
                   (is (= 1 (count obj-datoms)))
                   (is (true? (sync-large-title/large-title-object? obj))))
                 (let [items (->> tx-data
                                  (keep (fn [item]
                                          (when (and (vector? item)
                                                     (= :db/add (nth item 0))
                                                     (= :logseq.property.sync/large-title-object (nth item 2))
                                                     (true? (sync-large-title/large-title-object? (nth item 3))))
                                            {:e (nth item 1)
                                             :obj (nth item 3)})))
                                  (distinct))]
                   (is (= 1 (count items))))
                 (-> (p/let [result (sync-large-title/rehydrate-large-titles!
                                     test-repo
                                     {:tx-data tx-data
                                      :conn conn
                                      :graph-id "graph-1"
                                      :download-fn download-fn
                                      :aes-key nil
                                      :get-conn-f worker-state/get-datascript-conn
                                      :graph-e2ee?-f sync-crypt/graph-e2ee?
                                      :ensure-graph-aes-key-f sync-crypt/<ensure-graph-aes-key
                                      :fail-fast-f db-sync/fail-fast})
                             _ (is (some? result))
                             block (d/entity @conn block-id)]
                       (is (= [{:asset-uuid "title-1" :asset-type "txt"}] @download-calls))
                       (is (= "rehydrated-title" (:block/title block))))
                     (p/finally done))))))))

(deftest rehydrate-large-title-tempid-test
  (testing "rehydrate resolves remote tx tempids to the applied entity"
    (async done
           (let [conn (db-test/create-conn-with-blocks
                       {:pages-and-blocks
                        [{:page {:block/title "tempid-rehydrate-page"}}]})
                 page (db-test/find-page-by-title @conn "tempid-rehydrate-page")
                 page-id (:db/id page)
                 block-uuid (random-uuid)
                 tempid (str block-uuid)
                 obj {:asset-uuid "title-tempid" :asset-type "txt"}
                 tx-data [[:db/add tempid :block/uuid block-uuid]
                          [:db/add tempid :block/title ""]
                          [:db/add tempid :block/page page-id]
                          [:db/add tempid :block/parent page-id]
                          [:db/add tempid :block/order "a0"]
                          [:db/add tempid :block/created-at 1]
                          [:db/add tempid :block/updated-at 1]
                          [:db/add tempid :logseq.property.sync/large-title-object obj]]
                 download-calls (atom [])
                 download-fn (fn [_repo _graph-id obj* _aes-key]
                               (swap! download-calls conj obj*)
                               (p/resolved "rehydrated tempid title"))]
             (with-datascript-conns conn nil
               (fn []
                 (d/transact! conn tx-data)
                 (let [block-id (:db/id (d/entity @conn [:block/uuid block-uuid]))]
                   (is (int? block-id))
                   (-> (p/let [_ (sync-large-title/rehydrate-large-titles!
                                  test-repo
                                  {:tx-data tx-data
                                   :conn conn
                                   :graph-id "graph-1"
                                   :download-fn download-fn
                                   :aes-key nil
                                   :get-conn-f worker-state/get-datascript-conn
                                   :graph-e2ee?-f sync-crypt/graph-e2ee?
                                   :ensure-graph-aes-key-f sync-crypt/<ensure-graph-aes-key
                                   :fail-fast-f db-sync/fail-fast})
                               block (d/entity @conn [:block/uuid block-uuid])
                               tempid-ent (d/entity @conn tempid)]
                         (is (= [obj] @download-calls))
                         (is (= block-id (:db/id block)))
                         (is (= "rehydrated tempid title" (:block/title block)))
                         (is (nil? tempid-ent)))
                       (p/catch (fn [e]
                                  (is false (str e))))
                       (p/finally done)))))))))

(deftest rehydrate-large-titles-from-db-skips-missing-object-attr-test
  (let [conn (d/create-conn db-schema/schema)
        calls (atom [])]
    (with-datascript-conns conn nil
      (fn []
        (is (nil? (sync-large-title/rehydrate-large-titles-from-db!
                   test-repo
                   "graph-1"
                   {:get-conn-f worker-state/get-datascript-conn
                    :rehydrate-large-titles!-f (fn [& args]
                                                 (swap! calls conj args)
                                                 (p/resolved nil))})))
        (is (empty? @calls))))))

(deftest rehydrate-large-titles-from-db-reads-unindexed-object-attr-test
  (async done
         (let [conn (d/create-conn db-schema/schema)
               obj {:asset-uuid "title-unindexed" :asset-type "txt"}
               calls (atom [])]
           (d/transact! conn [{:db/id 100
                               :block/title ""
                               :logseq.property.sync/large-title-object obj}])
           (with-datascript-conns conn nil
             (fn []
               (-> (sync-large-title/rehydrate-large-titles-from-db!
                    test-repo
                    "graph-1"
                    {:get-conn-f worker-state/get-datascript-conn
                     :rehydrate-large-titles!-f (fn [repo opts]
                                                  (swap! calls conj [repo opts])
                                                  (p/resolved nil))})
                   (p/then (fn [_]
                             (is (= [[test-repo
                                      {:tx-data [[:db/add
                                                  100
                                                  :logseq.property.sync/large-title-object
                                                  obj]]
                                       :graph-id "graph-1"}]]
                                    @calls))
                             (done)))
                   (p/catch (fn [e]
                              (is false (str e))
                              (done)))))))))

(defn- apply-template-to-empty-target!
  [conn template-root-uuid empty-target-uuid]
  (let [template-root (d/entity @conn [:block/uuid template-root-uuid])
        empty-target (d/entity @conn [:block/uuid empty-target-uuid])
        template-blocks (->> (ldb/get-block-and-children @conn template-root-uuid
                                                         {:include-property-block? true})
                             rest)
        blocks-to-insert (cons (assoc (first template-blocks)
                                      :logseq.property/used-template (:db/id template-root))
                               (rest template-blocks))]
    (apply-ops!
     conn
     [[:apply-template [(:db/id template-root)
                        (:db/id empty-target)
                        {:sibling? true
                         :replace-empty-target? true
                         :template-blocks blocks-to-insert}]]]
     local-tx-meta)))

(defn- apply-template-with-opts!
  [conn template-root-uuid target-uuid opts]
  (let [template-root (d/entity @conn [:block/uuid template-root-uuid])
        target (d/entity @conn [:block/uuid target-uuid])
        template-blocks (->> (ldb/get-block-and-children @conn template-root-uuid
                                                         {:include-property-block? true})
                             rest)
        blocks-to-insert (cons (assoc (first template-blocks)
                                      :logseq.property/used-template (:db/id template-root))
                               (rest template-blocks))]
    (apply-ops!
     conn
     [[:apply-template [(:db/id template-root)
                        (:db/id target)
                        (merge {:sibling? true
                                :template-blocks blocks-to-insert}
                               opts)]]]
     local-tx-meta)))

(defn- undo-all!
  [repo]
  (loop [n 0]
    (let [result (undo-redo/undo repo)]
      (when-not (= :frontend.worker.undo-redo/empty-undo-stack result)
        (when (> n 128)
          (throw (ex-info "undo loop exceeded" {:count n})))
        (recur (inc n))))))

(defn- redo-all!
  [repo]
  (loop [n 0]
    (let [result (undo-redo/redo repo)]
      (when-not (= :frontend.worker.undo-redo/empty-redo-stack result)
        (when (> n 128)
          (throw (ex-info "redo loop exceeded" {:count n})))
        (recur (inc n))))))

(defn- select-offline-inserted-three
  [conn template-root-uuid]
  (let [all-three-ids (d/q '[:find [?b ...]
                             :in $ ?title
                             :where
                             [?b :block/title ?title]]
                           @conn
                           "3")
        all-threes (mapv #(d/entity @conn %) all-three-ids)]
    (or (some (fn [b]
                (when (not= template-root-uuid
                            (some-> b :block/parent :block/uuid))
                  b))
              all-threes)
        (first all-threes))))

(defn- select-offline-inserted-one
  [conn template-root-uuid]
  (let [all-one-ids (d/q '[:find [?b ...]
                           :in $ ?title
                           :where
                           [?b :block/title ?title]]
                         @conn
                         "1")
        all-ones (mapv #(d/entity @conn %) all-one-ids)]
    (or (some (fn [b]
                (when (not= template-root-uuid
                            (some-> b :block/parent :block/uuid))
                  b))
              all-ones)
        (first all-ones))))

(defn- setup-rebase-apply-template-repro-state
  []
  (let [template-root-uuid (random-uuid)
        template-1-uuid (random-uuid)
        template-2-uuid (random-uuid)
        template-3-uuid (random-uuid)
        empty-target-uuid (random-uuid)
        local-empty-uuid (random-uuid)
        seed-conn (db-test/create-conn-with-blocks
                   {:pages-and-blocks
                    [{:page {:block/title "page 1"}
                      :blocks [{:block/title "seed"}]}]})
        seed-page (db-test/find-page-by-title @seed-conn "page 1")
        page-id (:db/id seed-page)
        client-ops-conn (new-client-ops-db)]
    (apply-ops!
     seed-conn
     [[:insert-blocks [[{:block/uuid template-root-uuid
                         :block/title "template 1"
                         :block/tags #{:logseq.class/Template}}
                        {:block/uuid template-1-uuid
                         :block/title "1"
                         :block/parent [:block/uuid template-root-uuid]}
                        {:block/uuid template-2-uuid
                         :block/title "2"
                         :block/parent [:block/uuid template-1-uuid]}
                        {:block/uuid template-3-uuid
                         :block/title "3"
                         :block/parent [:block/uuid template-root-uuid]}]
                       page-id
                       {:sibling? false
                        :keep-uuid? true}]]
      [:insert-blocks [[{:block/uuid empty-target-uuid
                         :block/title ""}]
                       page-id
                       {:sibling? false
                        :keep-uuid? true}]]]
     local-tx-meta)
    {:template-root-uuid template-root-uuid
     :template-1-uuid template-1-uuid
     :template-2-uuid template-2-uuid
     :template-3-uuid template-3-uuid
     :empty-target-uuid empty-target-uuid
     :local-empty-uuid local-empty-uuid
     :seed-conn seed-conn
     :client-ops-conn client-ops-conn}))

(deftest compound-template-and-insert-upload-test
  (doseq [keep-uuid? [false true]
          template-first? [false true]
          explicit-sibling? [false true]]
    (let [{:keys [template-root-uuid empty-target-uuid seed-conn client-ops-conn]}
          (setup-rebase-apply-template-repro-state)
          conn (d/conn-from-db @seed-conn)
          server-conn (d/conn-from-db @seed-conn)
          seed (db-test/find-block-by-content @conn "seed")
          template-op [:apply-template [template-root-uuid empty-target-uuid
                                        (if explicit-sibling? {:sibling? true} {})]]
          insert-op [:insert-blocks [[{:block/uuid (random-uuid) :block/title "Compound followup"}]
                                    (:block/uuid seed) {:sibling? true :keep-uuid? keep-uuid?}]]]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (apply-ops! conn (if template-first? [template-op insert-op] [insert-op template-op]) local-tx-meta)
          (let [followup-uuid (:block/uuid (db-test/find-block-by-content @conn "Compound followup"))
                tx (:tx-data (ldb/transact! server-conn [[:db/add (:db/id seed) :block/title "Remote seed"]]))]
            (sync-apply/apply-remote-tx! test-repo nil tx)
            (is (= "Compound followup" (:block/title (d/entity @conn [:block/uuid followup-uuid]))))
            (is (= 2 (count (d/q '[:find [?e ...] :where [?e :block/title "3"]] @conn))))
            (upload-pending-and-assert-converged! conn server-conn)))))))

(deftest rebase-template-after-target-permanently-deleted-test
  (let [{:keys [template-root-uuid empty-target-uuid seed-conn client-ops-conn]}
        (setup-rebase-apply-template-repro-state)
        conn (d/conn-from-db @seed-conn)
        server-conn (d/conn-from-db @seed-conn)
        seed (db-test/find-block-by-content @conn "seed")]
    (with-datascript-conns conn client-ops-conn
      (fn []
        (apply-template-to-empty-target! conn template-root-uuid empty-target-uuid)
        (apply-ops! conn [[:delete-blocks [[empty-target-uuid] {}]]
                         [:recycle-delete-permanently [empty-target-uuid]]] local-tx-meta)
        (let [tx (:tx-data (ldb/transact! server-conn [[:db/add (:db/id seed) :block/title "Remote seed"]]))]
          (sync-apply/apply-remote-tx! test-repo nil tx))
        (is (nil? (d/entity @conn [:block/uuid empty-target-uuid])))
        (is (= 1 (count (d/q '[:find [?e ...] :where [?e :block/title "2"]] @conn))))
        (upload-pending-and-assert-converged! conn server-conn)))))

(deftest template-uploads-after-rebase-and-undo-redo-test
  (doseq [rebase? [false true]
          undo-redo? [false true]]
    (let [{:keys [template-root-uuid empty-target-uuid seed-conn client-ops-conn]}
          (setup-rebase-apply-template-repro-state)
          ;; A graph that rebases and uploads syncs.
          _ (mark-graph-synced! seed-conn)
          conn (d/conn-from-db @seed-conn)
          server-conn (d/conn-from-db @seed-conn)
          seed (db-test/find-block-by-content @conn "seed")]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (with-redefs [undo-redo/*apply-history-action! (atom sync-apply/apply-history-action!)]
              (apply-template-to-empty-target! conn template-root-uuid empty-target-uuid)
              (let [inserted (select-offline-inserted-three conn template-root-uuid)
                    inserted-uuid (:block/uuid inserted)]
                (is (uuid? inserted-uuid))
                (when undo-redo?
                  (undo-redo/undo test-repo)
                  (undo-redo/redo test-repo))
                (when rebase?
                  (let [tx (:tx-data (ldb/transact! server-conn
                                                  [[:db/add (:db/id seed) :block/title "Remote seed"]]))]
                    (sync-apply/apply-remote-tx! test-repo nil tx)))
                (is (= "3" (:block/title (d/entity @conn [:block/uuid inserted-uuid]))))
                (upload-pending-and-assert-converged! conn server-conn))))))))

(defn- setup-template-text-property-state
  [explicit-value-block? with-reference? nonempty-target?]
  (let [{:keys [seed-conn template-3-uuid empty-target-uuid] :as state}
        (setup-rebase-apply-template-repro-state)
        property-id :user.property/template-notes
        page-uuid (:block/uuid (db-test/find-page-by-title @seed-conn "page 1"))
        text (str "Template notes" (when with-reference? (str "\n" (page-ref/->page-ref page-uuid))))]
    (outliner-property/upsert-property! seed-conn property-id
                                        {:logseq.property/type :default :db/cardinality :db.cardinality/one}
                                        {:property-name "template-notes"})
    (if explicit-value-block?
      (outliner-property/create-property-text-block! seed-conn [:block/uuid template-3-uuid]
                                                     property-id text {})
      (outliner-property/set-block-property! seed-conn [:block/uuid template-3-uuid] property-id text))
    (when nonempty-target?
      (ldb/transact! seed-conn [[:db/add [:block/uuid empty-target-uuid] :block/title "Existing target"]]))
    (assoc state :property-text text :reference-uuid (when with-reference? page-uuid))))

(defn- assert-template-text-property
  [db inserted-uuid value-uuid source-uuid text reference-uuid]
  (let [copied (d/entity db [:block/uuid inserted-uuid])
        value (:user.property/template-notes copied)
        original (:user.property/template-notes (d/entity db [:block/uuid source-uuid]))]
    (is (= "3" (:block/title copied)))
    (is (= (str "Edited " text) (:v (first (d/datoms db :eavt (:db/id value) :block/title)))))
    (is (= text (:v (first (d/datoms db :eavt (:db/id original) :block/title)))))
    (is (= value-uuid (:block/uuid value)))
    (is (= inserted-uuid (:block/uuid (:block/parent value))))
    (is (= source-uuid (:block/uuid (:block/parent original))))
    (when reference-uuid
      (is (contains? (set (map :block/uuid (:block/refs value))) reference-uuid)))))

(deftest template-text-property-uploads-after-rebase-and-undo-redo-test
  (doseq [explicit-value-block? [false true]
          with-reference? [false true]
          nonempty-target? [false true]
          rebase? [false true]
          undo-redo? [false true]
          edit-before-rebase? [false true]]
    (testing (pr-str {:explicit-value-block? explicit-value-block? :with-reference? with-reference?
                     :nonempty-target? nonempty-target? :rebase? rebase?
                     :undo-redo? undo-redo? :edit-before-rebase? edit-before-rebase?})
      (let [{:keys [template-root-uuid template-3-uuid empty-target-uuid seed-conn client-ops-conn
                    property-text reference-uuid]}
            (setup-template-text-property-state explicit-value-block? with-reference? nonempty-target?)
            ;; A graph that rebases and uploads syncs.
            _ (mark-graph-synced! seed-conn)
            conn (d/conn-from-db @seed-conn)
            server-conn (d/conn-from-db @seed-conn)
            seed (db-test/find-block-by-content @conn "seed")
            source-value (:user.property/template-notes (d/entity @conn [:block/uuid template-3-uuid]))]
        (with-datascript-conns conn client-ops-conn
          (fn []
            (with-redefs [undo-redo/*apply-history-action! (atom sync-apply/apply-history-action!)]
              (apply-template-with-opts! conn template-root-uuid empty-target-uuid {:sibling? true})
              (let [inserted (select-offline-inserted-three conn template-root-uuid)
                    inserted-uuid (:block/uuid inserted)
                    value-uuid (:block/uuid (:user.property/template-notes inserted))
                    edit! #(apply-ops! conn [[:save-block [(cond-> {:block/uuid value-uuid
                                                                   :block/title (str "Edited " property-text)}
                                                            reference-uuid (assoc :block/refs [{:block/uuid reference-uuid}])) {}]]]
                                      local-tx-meta)]
                (is (uuid? value-uuid))
                (is (not= (:block/uuid source-value) value-uuid))
                (when undo-redo?
                  (undo-redo/undo test-repo)
                  (undo-redo/redo test-repo))
                (when edit-before-rebase? (edit!))
                (when rebase?
                  (doseq [title ["Remote seed" "Remote seed again"]]
                    (let [tx (:tx-data (ldb/transact! server-conn [[:db/add (:db/id seed) :block/title title]]))]
                      (sync-apply/apply-remote-tx! test-repo nil tx))))
                (when-not edit-before-rebase? (edit!))
                (upload-pending-and-assert-converged! conn server-conn)
                (doseq [db [@conn @server-conn]]
                  (assert-template-text-property db inserted-uuid value-uuid template-3-uuid
                                                 property-text reference-uuid))))))))))

(deftest rebase-apply-template-preserves-followup-insert-target-uuid-test
  (testing "rebase should replay apply-template with stable UUIDs so follow-up insert-blocks is not dropped"
    (let [{:keys [template-root-uuid empty-target-uuid local-empty-uuid seed-conn client-ops-conn]}
          (setup-rebase-apply-template-repro-state)
          conn-a (d/conn-from-db @seed-conn)
          conn-b (d/conn-from-db @seed-conn)
          remote-txs (atom [])]
      (d/listen! conn-b ::capture-rebase-apply-template
                 (fn [tx-report]
                   (swap! remote-txs conj
                          {:tx-data (db-normalize/normalize-tx-data
                                     (:db-after tx-report)
                                     (:db-before tx-report)
                                     (:tx-data tx-report))
                           :outliner-op (get-in tx-report [:tx-meta :outliner-op])})))
      (try
        (apply-template-to-empty-target! conn-b template-root-uuid empty-target-uuid)
        (with-datascript-conns conn-a client-ops-conn
          (fn []
            (apply-template-to-empty-target! conn-a template-root-uuid empty-target-uuid)
            (let [inserted-three (select-offline-inserted-three conn-a template-root-uuid)]
              (is (some? inserted-three))
              (outliner-core/insert-blocks! conn-a [{:block/uuid local-empty-uuid :block/title ""}]
                                            inserted-three
                                            {:sibling? true :keep-uuid? true})
              (outliner-core/delete-blocks! conn-a [inserted-three] {})
              (let [pending-before (#'sync-apply/pending-txs test-repo)
                    insert-tx-id (some->> pending-before
                                          (filter #(= :insert-blocks (:outliner-op %)))
                                          last
                                          :tx-id)
                    error (try
                            (#'sync-apply/apply-remote-txs! test-repo nil @remote-txs)
                            nil
                            (catch :default e
                              e))
                    insert-pending-after (#'sync-apply/pending-tx-by-id test-repo insert-tx-id)
                    local-empty-block (d/entity @conn-a [:block/uuid local-empty-uuid])]
                (is (uuid? insert-tx-id))
                (is (seq @remote-txs))
                (is (nil? error) (some-> error ex-message))
                (is (some? insert-pending-after))
                (is (= :rebase (:outliner-op insert-pending-after)))
                (is (some? local-empty-block))
                (let [validation (db-validate/validate-local-db! @conn-a)]
                  (is (empty? (non-recycle-validation-entities validation))
                      (str (:errors validation))))))))
        (finally
          (d/unlisten! conn-b ::capture-rebase-apply-template))))))

(deftest apply-history-action-redo-after-apply-template-undo-all-preserves-followup-insert-test
  (testing "apply-template then insert-blocks should replay on redo after both are undone"
    (let [{:keys [template-root-uuid empty-target-uuid seed-conn client-ops-conn]}
          (setup-rebase-apply-template-repro-state)
          conn (d/conn-from-db @seed-conn)
          followup-uuid (random-uuid)
          prev-apply-action @undo-redo/*apply-history-action!]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! undo-redo/*apply-history-action! sync-apply/apply-history-action!)
          (try
            (apply-template-to-empty-target! conn template-root-uuid empty-target-uuid)
            (let [inserted-three (select-offline-inserted-three conn template-root-uuid)]
              (is (some? inserted-three))
              (apply-ops! conn
                          [[:insert-blocks [[{:block/uuid followup-uuid
                                              :block/title "followup"}]
                                            (:db/id inserted-three)
                                            {:sibling? true
                                             :keep-uuid? true}]]]
                          local-tx-meta)
              (undo-all! test-repo)
              (is (nil? (d/entity @conn [:block/uuid followup-uuid])))
              (redo-all! test-repo)
              (let [followup (d/entity @conn [:block/uuid followup-uuid])]
                (is (some? followup))
                (is (= "followup" (:block/title followup)))))
            (finally
              (reset! undo-redo/*apply-history-action! prev-apply-action))))))))

(deftest apply-history-action-redo-after-non-empty-template-insert-preserves-followup-insert-test
  (testing "non-empty apply-template + insert-blocks should replay on redo after undo-all"
    (let [{:keys [template-root-uuid empty-target-uuid seed-conn client-ops-conn]}
          (setup-rebase-apply-template-repro-state)
          conn (d/conn-from-db @seed-conn)
          followup-uuid (random-uuid)
          prev-apply-action @undo-redo/*apply-history-action!]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! undo-redo/*apply-history-action! sync-apply/apply-history-action!)
          (try
            (d/transact! conn [[:db/add [:block/uuid empty-target-uuid] :block/title "target"]])
            (apply-template-with-opts! conn template-root-uuid empty-target-uuid {})
            (let [inserted-three (select-offline-inserted-three conn template-root-uuid)]
              (is (some? inserted-three))
              (apply-ops! conn
                          [[:insert-blocks [[{:block/uuid followup-uuid
                                              :block/title "followup"}]
                                            (:db/id inserted-three)
                                            {:sibling? true
                                             :keep-uuid? true}]]]
                          local-tx-meta)
              (undo-all! test-repo)
              (is (nil? (d/entity @conn [:block/uuid followup-uuid])))
              (redo-all! test-repo)
              (let [followup (d/entity @conn [:block/uuid followup-uuid])]
                (is (some? followup))
                (is (= "followup" (:block/title followup)))))
            (finally
              (reset! undo-redo/*apply-history-action! prev-apply-action))))))))

(deftest undo-redo-apply-template-without-template-blocks-keeps-followup-insert-target-test
  (testing "redo after apply-template (without template-blocks in original op) should preserve inserted target uuid"
    (let [{:keys [template-root-uuid empty-target-uuid seed-conn client-ops-conn]}
          (setup-rebase-apply-template-repro-state)
          conn (d/conn-from-db @seed-conn)
          followup-uuid (random-uuid)
          prev-apply-action @undo-redo/*apply-history-action!]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! undo-redo/*apply-history-action! sync-apply/apply-history-action!)
          (try
            ;; Match editor path: apply-template op only carries target/template ids + opts.
            (d/transact! conn [[:db/add [:block/uuid empty-target-uuid] :block/title "target"]])
            (apply-ops! conn
                        [[:apply-template [(:db/id (d/entity @conn [:block/uuid template-root-uuid]))
                                           (:db/id (d/entity @conn [:block/uuid empty-target-uuid]))
                                           {:sibling? true}]]]
                        local-tx-meta)
            (let [inserted-three (select-offline-inserted-three conn template-root-uuid)]
              (is (some? inserted-three))
              (apply-ops! conn
                          [[:insert-blocks [[{:block/uuid followup-uuid
                                              :block/title "followup"}]
                                            (:db/id inserted-three)
                                            {:sibling? true
                                             :keep-uuid? true}]]]
                          local-tx-meta)
              (undo-all! test-repo)
              (is (nil? (d/entity @conn [:block/uuid followup-uuid])))
              (redo-all! test-repo)
              (let [followup (d/entity @conn [:block/uuid followup-uuid])]
                (is (some? followup))
                (is (= "followup" (:block/title followup)))))
            (finally
              (reset! undo-redo/*apply-history-action! prev-apply-action))))))))

(deftest undo-redo-apply-template-without-template-blocks-rewrites-property-value-refs-test
  (testing "redo apply-template should not keep property value refs to template source blocks"
    (let [{:keys [template-root-uuid template-1-uuid template-3-uuid empty-target-uuid seed-conn client-ops-conn]}
          (setup-rebase-apply-template-repro-state)
          conn (d/conn-from-db @seed-conn)
          prev-apply-action @undo-redo/*apply-history-action!]
      (with-datascript-conns conn client-ops-conn
        (fn []
          (reset! undo-redo/*apply-history-action! sync-apply/apply-history-action!)
          (try
            (d/transact! conn [[:db/add [:block/uuid template-1-uuid] :user.property/p1 [:block/uuid template-3-uuid]]
                               [:db/add [:block/uuid empty-target-uuid] :block/title "target"]])
            (apply-ops! conn
                        [[:apply-template [(:db/id (d/entity @conn [:block/uuid template-root-uuid]))
                                           (:db/id (d/entity @conn [:block/uuid empty-target-uuid]))
                                           {:sibling? true}]]]
                        local-tx-meta)
            (let [inserted-one (select-offline-inserted-one conn template-root-uuid)
                  inserted-three (select-offline-inserted-three conn template-root-uuid)
                  property-value (:user.property/p1 inserted-one)
                  initial-ref-uuid (cond
                                     (map? property-value)
                                     (:block/uuid property-value)

                                     (and (vector? property-value)
                                          (= :block/uuid (first property-value)))
                                     (second property-value)

                                     :else
                                     property-value)]
              (is (= (:block/uuid inserted-three) initial-ref-uuid))
              (is (not= template-3-uuid initial-ref-uuid)))
            (undo-all! test-repo)
            (redo-all! test-repo)
            (let [inserted-one (select-offline-inserted-one conn template-root-uuid)
                  inserted-three (select-offline-inserted-three conn template-root-uuid)
                  property-value (:user.property/p1 inserted-one)
                  redone-ref-uuid (cond
                                    (map? property-value)
                                    (:block/uuid property-value)

                                    (and (vector? property-value)
                                         (= :block/uuid (first property-value)))
                                    (second property-value)

                                    :else
                                    property-value)]
              (is (= (:block/uuid inserted-three) redone-ref-uuid))
              (is (not= template-3-uuid redone-ref-uuid)))
            (finally
              (reset! undo-redo/*apply-history-action! prev-apply-action))))))))
