(ns logseq.db-sync.worker-large-op-memory-test
  (:require [logseq.test-text :refer [sample]]
            ["better-sqlite3" :as sqlite3]
            [clojure.string :as string]
            [datascript.core :as d]
            [logseq.db-sync.checksum :as sync-checksum]
            [logseq.db-sync.protocol :as protocol]
            [logseq.db-sync.storage :as storage]
            [logseq.db-sync.worker.handler.sync :as sync-handler]
            [logseq.db-sync.worker.ws :as ws]
            [logseq.db.frontend.validate :as db-validate]))

(def sqlite (if (find-ns 'nbb.core) (aget sqlite3 "default") sqlite3))

(defn- select-sql?
  [sql]
  (string/starts-with? (-> sql string/trim string/lower-case) "select"))

(defn- run-sql
  [^js stmt args]
  (.apply (.-run stmt) stmt (to-array args)))

(defn- all-sql
  [^js stmt args]
  (.apply (.-all stmt) stmt (to-array args)))

(defn- with-memory-sql
  [f]
  (let [db (new sqlite ":memory:" nil)
        sql #js {:_db db
                 :transaction (fn [f] ((.transaction db f)))
                 :exec (fn [sql-str & args]
                         (let [stmt (.prepare db sql-str)]
                           (if (select-sql? sql-str)
                             (all-sql stmt args)
                             (do
                               (run-sql stmt args)
                               nil))))
                 :close (fn []
                          (.close db))}]
    (try
      (f sql)
      (finally
        (.close sql)))))

(defn- large-block-insert-tx
  [page-uuid block-count]
  (let [block-uuids (mapv (fn [_idx] (random-uuid)) (range block-count))
        title-prefix (apply str (repeat 600 "x"))]
    {:block-uuids block-uuids
     :tx-data
     (vec
      (mapcat (fn [idx]
                (let [block-uuid (nth block-uuids idx)
                      eid (str block-uuid)]
                  [[:db/add eid :block/uuid block-uuid idx]
                   [:db/add eid :block/title (str title-prefix idx) idx]
                   [:db/add eid :block/page [:block/uuid page-uuid] idx]
                   [:db/add eid :block/parent [:block/uuid page-uuid] idx]
                   [:db/add eid :block/order "a0" idx]
                   [:db/add eid :block/created-at idx idx]
                   [:db/add eid :block/updated-at idx idx]]))
              (range block-count)))}))

(defn- sample-blocks-present?
  [db block-uuids]
  (every? (fn [idx]
            (some? (d/entity db [:block/uuid (nth block-uuids idx)])))
          [0 (quot (count block-uuids) 2) (dec (count block-uuids))]))

(defn- assert!
  [condition message]
  (when-not condition
    (throw (js/Error. message))))

(defn- assert-large-subtree-deletion!
  [^js self page-uuid block-uuids]
  (let [conn (.-conn self)
        sql (.-sql self)
        page-ref [:block/uuid page-uuid]
        child-ref [:block/uuid (first block-uuids)]
        parent-ref [:block/uuid (peek block-uuids)]]
    (d/transact! conn [{:db/ident :logseq.kv/db-type :kv/value "db"}
                       [:db/add child-ref :block/parent parent-ref]])
    (let [before (storage/get-t sql)
          entry {:tx (protocol/tx->transit [[:db/retractEntity page-ref]])
                 :tx-id (random-uuid)
                 :outliner-op :delete-page}
          result (with-redefs [ws/broadcast! (fn [& _] nil)]
                   (sync-handler/handle-tx-batch! self nil [entry] before))]
      (assert! (= "tx/batch/ok" (:type result))
               (str "expected stale page deletion to succeed, got " (:reason result)))
      (assert! (= (+ before 5) (:t result)) "expected the expanded deletion to use five chunks")
      (assert! (not-any? #(d/entity @conn [:block/uuid %]) (conj block-uuids page-uuid))
               "expected the page and every descendant to be deleted")
      (assert! (= (:checksum result) (sync-checksum/recompute-checksum @conn))
               "expanded deletion checksum differs from a full graph recompute"))))

(defn- run-large-op-memory-test!
  [{:keys [skip-final-store? skip-validation?]}]
  (with-memory-sql
    (fn [sql]
      (storage/init-schema! sql)
      (let [conn (storage/open-conn sql)
            page-uuid (random-uuid)
            _ (d/transact! conn [{:block/uuid page-uuid
                                  :block/name (sample "large-memory-page")
                                  :block/title (sample "large-memory-page")}])
            t-before (storage/get-t sql)
            {:keys [tx-data block-uuids]} (large-block-insert-tx page-uuid 2000)
            tx-entry {:tx (protocol/tx->transit tx-data)
                      :tx-id (random-uuid)
                      :outliner-op :insert-blocks}
            self #js {:sql sql
                      :conn conn
                      :schema-ready true}
            tx-report-count (atom 0)
            max-report-items (volatile! 0)
            max-checksum-items (volatile! 0)
            update-checksum sync-checksum/update-checksum
            response (try
                       (d/listen! conn ::large-op-memory-chunks
                                  (fn [{:keys [tx-data]}]
                                    (vswap! max-report-items max (count tx-data))
                                    (swap! tx-report-count inc)))
                       (with-redefs [d/store (if skip-final-store?
                                               (fn [_db] nil)
                                               d/store)
                                     db-validate/validate-tx-report
                                     (if skip-validation?
                                       (fn [_tx-report _options] [true nil])
                                       db-validate/validate-tx-report)
                                     sync-checksum/update-checksum
                                     (fn [checksum report]
                                       (vswap! max-checksum-items max (count (:tx-data report)))
                                       (update-checksum checksum report))
                                     ws/broadcast! (fn [& _] nil)]
                         (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))
                       (finally
                         (d/unlisten! conn ::large-op-memory-chunks)))]
        (assert! (= "tx/batch/ok" (:type response))
                 (str "expected tx/batch/ok, got " (pr-str response)))
        (assert! (> @tx-report-count 1)
                 (str "expected more than one chunk, got " @tx-report-count))
        (assert! (<= 1 @max-checksum-items @max-report-items)
                 (str "checksum input exceeded a single journal chunk: " @max-checksum-items))
        (assert! (= (sync-checksum/recompute-checksum @conn) (storage/get-checksum sql))
                 "stored checksum differs from a full graph recompute")
        (assert! (= (+ t-before @tx-report-count) (:t response))
                 (str "expected response t to advance by visible chunks, got " (:t response)))
        (let [page (sync-handler/pull-response self t-before)]
          (assert! (= (:head-t page) (:t response)) "expected the upload to span multiple journal pages")
          (assert! (empty? (:txs response)) "upload acknowledgement buffered a multi-page journal")
          (js/console.log (str "upload ack bytes=" (count (protocol/encode-message response)))))
        (assert! (= @tx-report-count (count (storage/fetch-tx-since sql t-before)))
                 "expected large tx chunks to be persisted as visible tx log entries")
        (assert! (sample-blocks-present? @conn block-uuids)
                 "expected sampled large tx blocks to be persisted")
        (assert-large-subtree-deletion! self page-uuid block-uuids)))))

(defn- run-client-split-large-op-memory-test!
  [{:keys [serial?]}]
  (with-memory-sql
    (fn [sql]
      (storage/init-schema! sql)
      (let [conn (storage/open-conn sql)
            page-uuid (random-uuid)
            _ (d/transact! conn [{:block/uuid page-uuid
                                  :block/name (sample "large-memory-page")
                                  :block/title (sample "large-memory-page")}])
            t-before (storage/get-t sql)
            {:keys [tx-data block-uuids]} (large-block-insert-tx page-uuid 2000)
            tx-id (random-uuid)
            tx-entries (mapv (fn [chunk]
                               {:tx (protocol/tx->transit chunk)
                                :tx-id tx-id
                                :outliner-op :insert-blocks})
                             (partition-all 392 tx-data))
            self #js {:sql sql
                      :conn conn
                      :schema-ready true}
            tx-report-count (atom 0)
            response (try
                       (d/listen! conn ::large-op-memory-client-split
                                  (fn [_tx-report]
                                    (swap! tx-report-count inc)))
                       (with-redefs [ws/broadcast! (fn [& _] nil)]
                         (if serial?
                           (loop [t-before* t-before
                                  [tx-entry & more] tx-entries
                                  response nil]
                             (if tx-entry
                               (let [response* (sync-handler/handle-tx-batch! self nil [tx-entry] t-before*)]
                                 (assert! (= "tx/batch/ok" (:type response*))
                                          (str "expected tx/batch/ok, got " (pr-str response*)))
                                 (recur (:t response*) more response*))
                               response))
                           (sync-handler/handle-tx-batch! self nil tx-entries t-before)))
                       (finally
                         (d/unlisten! conn ::large-op-memory-client-split)))]
        (assert! (= "tx/batch/ok" (:type response))
                 (str "expected tx/batch/ok, got " (pr-str response)))
        (assert! (= (count tx-entries) @tx-report-count)
                 (str "expected one tx report per client split entry, got " @tx-report-count))
        (assert! (= (+ t-before @tx-report-count) (:t response))
                 (str "expected response t to advance by client split entries, got " (:t response)))
        (assert! (= @tx-report-count (count (storage/fetch-tx-since sql t-before)))
                 "expected client split tx entries to be persisted as visible tx log entries")
        (assert! (sample-blocks-present? @conn block-uuids)
                 "expected sampled client split blocks to be persisted")))))

(defn- run-open-sql-memory-test!
  []
  (with-memory-sql
    (fn [sql]
      (storage/init-schema! sql)
      (let [conn (storage/open-conn sql)
            page-uuid (random-uuid)]
        (d/transact! conn [{:block/uuid page-uuid
                            :block/name (sample "large-memory-page")
                            :block/title (sample "large-memory-page")}])
        (assert! (some? (d/entity @conn [:block/uuid page-uuid]))
                 "expected setup page to be persisted")))))

(defn- run-prepare-memory-test!
  []
  (let [page-uuid (random-uuid)
        {:keys [tx-data]} (large-block-insert-tx page-uuid 2000)
        tx-entry {:tx (protocol/tx->transit tx-data)
                  :tx-id (random-uuid)
                  :outliner-op :insert-blocks}]
    (assert! (= 14000 (count tx-data))
             "expected generated tx data")
    (assert! (string? (:tx tx-entry))
             "expected transit tx payload")))

(defn- run-pull-backlog-memory-test! []
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            self #js {:sql sql :conn conn :schema-ready true}
            subjects (repeatedly 8 random-uuid)
            body (apply str (repeat 2800 "x"))
            count* 3600]
        (storage/with-sql-transaction!
         sql (fn []
               (doseq [t (range 1 (inc count*))]
                 (let [title (str body t)
                       items (mapv (fn [id] [:db/add [:block/uuid id] :block/title title]) subjects)]
                   (storage/append-tx! sql t (protocol/tx->transit items) t :save-block nil)))
               (storage/set-t! sql count*)))
        (loop [since 0 pages 0 largest 0]
          (let [{:keys [t head-t txs] :as response} (sync-handler/pull-response self since)
                encoded-size (count (protocol/encode-message response))
                largest (max largest encoded-size)]
            (assert! (<= encoded-size (* 2 1024 1024))
                     (str "oversized journal response: " encoded-size " bytes"))
            (assert! (and (< since t) (= (range (inc since) (inc t)) (map :t txs)))
                     "expected the next contiguous suffix")
            (if (< t count*)
              (do
                (assert! (= head-t count*) "expected the server head on partial pages")
                (recur t (inc pages) largest))
              (do
                (assert! (= t count*) "expected to reach the server head")
                (js/console.log (str "pull rows=" t ", pages=" (inc pages)
                                     ", max encoded page=" largest))))))))))

(defn- run-mode!
  [mode]
  (case mode
    "baseline" nil
    "open-sql" (run-open-sql-memory-test!)
    "prepare" (run-prepare-memory-test!)
    "pull-backlog" (run-pull-backlog-memory-test!)
    "apply" (run-large-op-memory-test! nil)
    "apply-client-split" (run-client-split-large-op-memory-test! nil)
    "apply-client-split-serial" (run-client-split-large-op-memory-test! {:serial? true})
    "apply-no-store" (run-large-op-memory-test! {:skip-final-store? true})
    "apply-no-validation" (run-large-op-memory-test! {:skip-validation? true})
    "apply-no-store-validation" (run-large-op-memory-test! {:skip-final-store? true
                                                            :skip-validation? true})
    (run-large-op-memory-test! nil)))

(defn main [& args]
  (try
    (let [mode (or (first args) "apply")]
      (run-mode! mode)
      (js/console.log (str "large op memory test passed: " mode)))
    (js/process.exit 0)
    (catch :default error
      (js/console.error error)
      (js/process.exit 1))))
