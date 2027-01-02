(ns logseq.db-sync.worker-handler-sync-test
  (:require ["better-sqlite3" :as sqlite3]
            [cljs.test :refer [async deftest is testing]]
            [cognitect.transit :as transit]
            [clojure.string :as string]
            [datascript.core :as d]
            [logseq.db :as ldb]
            [logseq.db-sync.checksum :as sync-checksum]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.index :as index]
            [logseq.db-sync.malli-schema :as db-sync-schema]
            [logseq.db-sync.protocol :as protocol]
            [logseq.db-sync.snapshot :as snapshot]
            [logseq.db-sync.storage :as storage]
            [logseq.db-sync.test-sql :as test-sql]
            [logseq.db-sync.worker.http :as http]
            [logseq.db-sync.worker.handler.sync :as sync-handler]
            [logseq.db-sync.worker.handler.semantic :as semantic-handler]
            [logseq.db-sync.worker.asset-link :as asset-link]
            [logseq.db-sync.worker.ws :as ws]
            [logseq.db.common.normalize :as db-normalize]
            [logseq.db.frontend.schema :as db-schema]
            [logseq.db.sqlite.create-graph :as create-graph]
            [logseq.db.sqlite.export :as sqlite-export]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.page :as outliner-page]
            [logseq.outliner.property :as outliner-property]
            [logseq.outliner.recycle :as outliner-recycle]
            [promesa.core :as p]))

(def sqlite (if (find-ns 'nbb.core) (aget sqlite3 "default") sqlite3))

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
                         (let [^js stmt (.prepare db sql-str)]
                           (if (.-reader stmt)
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

(defn- with-memory-sql-async [f]
  (let [db (new sqlite ":memory:" nil)
        sql #js {:_db db
                 :transaction (fn [f] ((.transaction db f)))
                 :exec (fn [sql-str & args]
                         (let [^js stmt (.prepare db sql-str)]
                           (if (.-reader stmt)
                             (all-sql stmt args)
                             (do (run-sql stmt args) nil))))
                 :close (fn [] (.close db))}]
    (-> (f sql)
        (p/finally #(.close sql)))))

(deftest rejected-entry-rolls-back-graph-and-journal-test
  (doseq [[failure-sql meta-key] [["insert into kvs" nil] ["insert into tx_log" nil]
                                ["insert into sync_meta" "t"] ["insert into sync_meta" "checksum"]]]
    (testing (str "failure after " failure-sql " leaves only the accepted prefix")
      (with-memory-sql
        (fn [sql]
          (let [conn (storage/open-conn sql)
                self #js {:sql sql :conn conn :schema-ready true}
                first-uuid (random-uuid)
                failed-uuid (random-uuid)
                first-id (random-uuid)
                failed-id (random-uuid)
                entry (fn [id u title]
                        {:tx-id id :outliner-op :save-block
                         :tx (protocol/tx->transit [{:block/uuid u :block/title title}])})
                accepted (entry first-id first-uuid "accepted user content")
                rejected (entry failed-id failed-uuid "retryable user content")
                original-exec (.-exec sql)
                armed? (atom false)
                _ (d/listen! conn ::arm-failure (fn [_] (reset! armed? true)))
                _ (set! (.-exec sql)
                        (fn [query & args]
                          (let [result (.apply original-exec sql (to-array (cons query args)))]
                            (when (and @armed? (string/includes? query failure-sql)
                                       (or (nil? meta-key) (= meta-key (first args))))
                              (throw (js/Error. "Injected storage failure after write")))
                            result)))
                response (try
                           (with-redefs [ws/broadcast! (fn [& _] nil)]
                             (sync-handler/handle-tx-batch! self nil [accepted rejected] 0))
                           (finally
                             (set! (.-exec sql) original-exec)
                             (d/unlisten! conn ::arm-failure)))]
            (is (= "tx/reject" (:type response)))
            (is (true? (:retryable response)))
            (is (= [first-id] (:success-tx-ids response)))
            (is (= failed-id (:failed-tx-id response)))
            (is (= 1 (:t response)))
            (is (nil? (d/entity @conn [:block/uuid failed-uuid])))
            (is (nil? (d/entity @(storage/open-conn sql) [:block/uuid failed-uuid])))
            (is (= 1 (count (storage/fetch-tx-since sql 0))))
            (is (= (storage/get-checksum sql) (sync-checksum/recompute-checksum @conn)))
            (let [retry (with-redefs [ws/broadcast! (fn [& _] nil)]
                          (sync-handler/handle-tx-batch! self nil [rejected] 1))]
              (is (= "tx/batch/ok" (:type retry)))
              (is (= "retryable user content"
                     (:block/title (d/entity @(storage/open-conn sql) [:block/uuid failed-uuid])))))))))))

(deftest rejected-write-does-not-reappear-after-an-unrelated-write-and-reopen
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            self #js {:sql sql :conn conn :schema-ready true}
            rejected-uuid (random-uuid)
            accepted-uuid (random-uuid)
            apply-entry! (fn [uuid title current-t]
                           (with-redefs [ws/broadcast! (fn [& _] nil)]
                             (sync-handler/handle-tx-batch!
                              self nil [{:tx-id (random-uuid)
                                         :outliner-op :save-block
                                         :tx (protocol/tx->transit [{:block/uuid uuid :block/title title}])}]
                              current-t)))
            seeded (apply-entry! accepted-uuid "before" 0)
            append-tx! storage/append-tx!
            rejected (with-redefs [storage/append-tx!
                                   (fn [& args]
                                     (apply append-tx! args)
                                     (throw (js/Error. "Injected failure after graph and journal writes")))]
                       (apply-entry! rejected-uuid "rejected" 1))]
        (is (= "tx/batch/ok" (:type seeded)))
        (is (= "tx/reject" (:type rejected)))
        (is (= 1 (storage/get-t sql)))
        (is (= "tx/batch/ok" (:type (apply-entry! accepted-uuid "accepted" 1))))
        (is (= 2 (count (storage/fetch-tx-since sql 0))))
        (let [reopened @(storage/open-conn sql)]
          (is (= "accepted" (:block/title (d/entity reopened [:block/uuid accepted-uuid]))))
          (is (nil? (d/entity reopened [:block/uuid rejected-uuid])))
          (is (= (storage/get-checksum sql) (sync-checksum/recompute-checksum reopened))))))))

(deftest missing-entity-and-invalid-data-rejections-are-not-retryable-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            self #js {:sql sql :conn conn :schema-ready true}]
        (doseq [entry [{:tx-id (random-uuid) :outliner-op :save-block :tx "not valid Transit"}
                      {:tx-id (random-uuid) :outliner-op :save-block
                       :tx (protocol/tx->transit
                            [[:db/add [:block/uuid (random-uuid)] :block/title "missing edit"]])}
                      {:tx-id (random-uuid) :outliner-op :delete-blocks
                       :tx (protocol/tx->transit [])}]]
          (let [response (sync-handler/handle-tx-batch! self nil [entry] 0)]
            (is (= "tx/reject" (:type response)))
            (is (false? (:retryable response)))
            (is (= 0 (:t response)))))))))

(deftest rejection-after-commit-is-retryable-and-valid-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            self #js {:sql sql :conn conn :schema-ready true}
            block-uuid (random-uuid)
            entry {:tx-id (random-uuid) :outliner-op :save-block
                   :tx (protocol/tx->transit [{:block/uuid block-uuid
                                             :block/title "committed before response failed"}])}
            reads (atom 0)
            response (with-redefs [ws/broadcast! (fn [& _] nil)
                                  sync-handler/current-checksum
                                  (fn [_]
                                    (if (= 1 (swap! reads inc))
                                      (throw (js/Error. "Injected checksum read failure"))
                                      (storage/get-checksum sql)))]
                       (sync-handler/handle-tx-batch! self nil [entry] 0))]
        (is (= "tx/reject" (:type response)))
        (is (true? (:retryable response)))
        (is (some? (ws/coerce-ws-server-message response)))
        (is (= 1 (:t response)))
        (is (= "committed before response failed"
               (:block/title (d/entity @(storage/open-conn sql) [:block/uuid block-uuid]))))))))

(deftest first-journal-batch-uses-the-encrypted-cloud-graph-checksum-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [self #js {:sql sql :env #js {"DB" #js {}}}
                  block-uuid (random-uuid)
                  entry {:tx-id (random-uuid) :outliner-op :save-block
                         :tx (protocol/tx->transit [{:block/uuid block-uuid
                                                      :block/name "ciphertext-name"
                                                      :block/title "ciphertext-title"}])}
                  request (js/Request. "http://localhost/sync/graph-1/tx/batch"
                                       #js {:method "POST"
                                            :body (js/JSON.stringify
                                                   (clj->js {:t-before 0
                                                             :txs [(update entry :tx-id str)]}))})]
              (p/with-redefs [common/<d1-all (fn [_db _query & [graph-id]]
                                               (is (= "graph-1" graph-id))
                                               (p/resolved #js [#js {:graph_ready_for_use 1
                                                                      :graph_e2ee 1}]))
                              ws/broadcast! (fn [& _] nil)]
                (p/let [response (sync-handler/handle-http self request)
                        raw (.text response)
                        ack (js->clj (js/JSON.parse raw) :keywordize-keys true)]
                  (is (= 200 (.-status response)))
                  (is (= "tx/batch/ok" (:type ack)))
                  (is (= 1 (:t ack)))
                  (is (= 1 (count (storage/fetch-tx-since sql 0))))
                  (let [restored (storage/open-conn sql)
                        report (d/with @restored [[:db/add [:block/uuid block-uuid]
                                                    :block/title "other-ciphertext"]])]
                    (is (true? (ldb/get-graph-rtc-e2ee? @restored)))
                    (is (= (:checksum ack)
                           (sync-checksum/recompute-checksum @restored)
                           (sync-checksum/recompute-checksum (:db-after report))))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest legacy-e2ee-graph-repairs-its-checksum-without-rewriting-its-journal-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [conn (storage/open-conn sql)
                  block-id (random-uuid)
                  _ (d/transact! conn [{:block/uuid block-id
                                        :block/name "encrypted-name"
                                        :block/title "encrypted-title"}])
                  old-digest (storage/get-checksum sql)
                  journal (storage/fetch-tx-since sql 0)
                  self #js {:sql sql :env #js {"DB" #js {}}}
                  request (js/Request. "http://localhost/sync/graph-1/pull")
                  started (p/deferred)
                  resume (p/deferred)
                  computes (atom 0)
                  recompute sync-checksum/<recompute-checksum-in-mode]
              (p/with-redefs [common/<d1-all (fn [_db _query & [graph-id]]
                                               (is (= "graph-1" graph-id))
                                               (p/resolved #js [#js {:graph_ready_for_use 1
                                                                      :graph_e2ee 1}]))
                              sync-checksum/<recompute-checksum-in-mode
                              (fn [db e2ee? signal]
                                (swap! computes inc)
                                (p/resolve started nil)
                                (p/then resume (fn [_] (recompute db e2ee? signal))))]
                (let [first-pull (sync-handler/handle-http self request)
                      second-pull (sync-handler/handle-http self (.clone request))]
                  (p/let [_ started]
                    (is (= old-digest (storage/get-checksum sql)))
                    (p/resolve resume nil)
                    (p/let [[first-response second-response] (p/all [first-pull second-pull])
                            first-payload (.text first-response)
                            second-payload (.text second-response)
                            pull (js->clj (js/JSON.parse first-payload) :keywordize-keys true)]
                      (is (= 1 @computes))
                      (is (= 200 (.-status first-response) (.-status second-response)))
                      (is (= first-payload second-payload))
                      (is (= 1 (:t pull)))
                      (is (= journal (storage/fetch-tx-since sql 0)))
                      (let [restored (storage/open-conn sql)]
                        (is (true? (ldb/get-graph-rtc-e2ee? @restored)))
                        (is (not= old-digest (:checksum pull)))
                        (is (= (:checksum pull) (storage/get-checksum sql)
                               (sync-checksum/recompute-checksum @restored)))
                        (is (= "encrypted-title" (:block/title (d/entity @restored [:block/uuid block-id]))))))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest journal-retains-client-tx-id-after-reopening-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            self #js {:sql sql :conn conn :schema-ready true}
            tx-id (random-uuid)
            entry {:tx-id tx-id :outliner-op :save-block
                   :tx (protocol/tx->transit [{:block/uuid (random-uuid) :block/title "user content"}])}]
        (with-redefs [ws/broadcast! (fn [& _] nil)]
          (is (= "tx/batch/ok" (:type (sync-handler/handle-tx-batch! self nil [entry] 0)))))
        (set! (.-conn self) (storage/open-conn sql))
        (let [response (sync-handler/pull-response self 0)]
          (is (= tx-id (get-in response [:txs 0 :tx-id])))
          (is (some? (ws/coerce-ws-server-message response))))))))

(deftest accepted-no-op-is-confirmed-by-journal-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            self #js {:sql sql :conn conn :schema-ready true}
            tx-id (random-uuid)
            entry {:tx-id tx-id :outliner-op :delete-blocks
                   :tx (protocol/tx->transit [[:db/retractEntity [:block/uuid (random-uuid)]]])}
            response (with-redefs [ws/broadcast! (fn [& _] nil)]
                       (sync-handler/handle-tx-batch! self nil [entry] 0))]
        (is (= "tx/batch/ok" (:type response)))
        (is (number? (:t-before response)))
        (when (number? (:t-before response))
          (is (= (:txs response)
                 (storage/fetch-tx-since (.-sql self) (:t-before response)))))
        (is (= 1 (:t response)))
        (is (= 0 (:t-before response)))
        (is (some? (ws/coerce-ws-server-message response)))
        (is (= [{:t 1 :tx (protocol/tx->transit []) :outliner-op :delete-blocks :tx-id tx-id}]
               (:txs (sync-handler/pull-response self 0))))
        (let [checksum (sync-checksum/recompute-checksum @conn)]
          (is (= checksum (:checksum response)))
          (is (= checksum (storage/get-checksum sql)))
          (set! (.-conn self) (storage/open-conn sql))
          (is (= checksum (:checksum (sync-handler/pull-response self 0)))))))))

(deftest reopening-journal-with-unanchored-empty-transaction-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (storage/init-schema! sql)
            (let [tx-id (random-uuid)
                  tx (protocol/tx->transit [])
                  self #js {:sql sql}]
              (storage/append-tx! sql 1 tx 0 :delete-blocks tx-id)
              (storage/set-t! sql 1)
              (is (nil? (storage/get-checksum sql)))
              (p/let [ready? (sync-handler/<ready-for-sync? self "graph-1")]
                (let [response (sync-handler/pull-response self 0)]
                  (is ready?)
                  (is (= 1 (:t response)))
                  (is (= [{:t 1 :tx tx :tx-id tx-id :outliner-op :delete-blocks}]
                         (:txs response)))
                  (is (= (sync-checksum/recompute-checksum @(.-conn self))
                         (:checksum response) (storage/get-checksum sql))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(defn- verify-checksum [self t server-checksum checksum]
  (let [body (js/JSON.stringify #js {"t" t "server-checksum" server-checksum "checksum" checksum})]
    (sync-handler/handle-http self (js/Request. "http://localhost/sync/graph-1/checksum/verify"
                                               #js {:method "POST" :body body}))))

(deftest legacy-large-title-checksum-is-repaired-on-mismatch-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [conn (storage/open-conn sql)
                  self #js {:sql sql}]
              (d/transact! conn [{:block/uuid (random-uuid)
                                  :block/name "legacy"
                                  :block/title ""
                                  :logseq.property.sync/large-title-object
                                  {:asset-uuid "legacy-title" :asset-type "txt"}}]
                           {:db-sync/skip-tx-log? true})
              (storage/set-checksum! sql "ffffffffffffffff")
              (p/let [ready? (sync-handler/<ready-for-sync? self "graph-1")
                      _ (is ready?)
                      _ (is (= "ffffffffffffffff" (storage/get-checksum sql)))
                      response (verify-checksum self 0 "ffffffffffffffff" "0000000000000000")]
                (is (= 200 (.-status response)))
                (is (zero? (storage/get-t sql)))
                (is (storage/verified-checksum? sql))
                (is (= (sync-checksum/recompute-checksum @(.-conn self))
                       (storage/get-checksum sql)))
                (is (not= "ffffffffffffffff" (storage/get-checksum sql)))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest legacy-checksum-repair-requires-a-current-client-mismatch-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [conn (storage/open-conn sql)
                  old "eb6b4d339cd4f3f7"
                  canonical "33be0e894dfdda13"
                  self #js {:sql sql}
                  stream (js/Request. "http://localhost/sync/graph-1/snapshot/stream")
                  scans (atom 0)
                  started (p/deferred)
                  finish (p/deferred)
                  recompute sync-checksum/<recompute-checksum-in-mode]
              (d/transact! conn [{:block/uuid (uuid "0180a55d-0000-7000-0000-000000000001")
                                 :block/name "𐐷-café"
                                 :block/title "中文🙂 café e\u0301"}]
                           {:db-sync/skip-tx-log? true})
              (storage/set-meta! sql :snapshot-uploading? false)
              (storage/set-verified-checksum! sql old)
              (storage/set-meta! sql :checksum-format 1)
              (p/with-redefs [sync-checksum/recompute-checksum
                              (fn [_] (throw (js/Error. "legacy checksum scan must yield")))
                              sync-checksum/<recompute-checksum-in-mode
                              (fn [db e2ee? signal]
                                (swap! scans inc)
                                (p/resolve started nil)
                                (p/then finish (fn [_] (recompute db e2ee? signal))))]
                (p/let [snapshot (sync-handler/handle-http self stream)
                        _ (.arrayBuffer snapshot)
                        pull (sync-handler/handle-http self (js/Request. "http://localhost/sync/graph-1/pull"))
                        body (.json pull)
                        match (verify-checksum self 0 old old)
                        stale (verify-checksum self 1 old canonical)
                        changed (verify-checksum self 0 canonical old)
                        invalid (verify-checksum self 0 old "invalid")]
                  (is (= 200 (.-status snapshot) (.-status pull) (.-status match)))
                  (is (= old (.get (.-headers snapshot) "x-snapshot-checksum") (aget body "checksum")))
                  (is (= 409 (.-status stale) (.-status changed)))
                  (is (= 400 (.-status invalid)))
                  (is (zero? @scans))
                  (let [one (verify-checksum self 0 old "0000000000000000")
                        two (verify-checksum self 0 old canonical)]
                    (p/let [_ started]
                      (is (= 1 @scans))
                      (is (= old (storage/get-checksum sql)))
                      (p/resolve finish nil)
                      (p/let [[first-result second-result] (p/all [one two])
                              first-body (.json first-result)
                              second-body (.json second-result)
                              reopened (verify-checksum #js {:sql sql} 0 canonical old)]
                        (is (= 200 (.-status first-result) (.-status second-result) (.-status reopened)))
                        (is (= canonical (aget first-body "checksum") (aget second-body "checksum") (storage/get-checksum sql)))
                        (is (= 0 (aget first-body "t") (storage/get-t sql)))
                        (is (storage/verified-checksum? sql))
                        (is (= 1 @scans))))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest reset-cancels-verification-of-legacy-checksum-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [conn (storage/open-conn sql)
                  self #js {:sql sql :state #js {:storage #js {} :getWebSockets (fn [] #js [])}}
                  started (p/deferred)
                  finish (p/deferred)
                  request (js/Request. "http://localhost/sync/graph-1/pull")
                  reset (js/Request. "http://localhost/admin/reset" #js {:method "DELETE"})]
              (d/transact! conn [{:block/uuid (random-uuid) :block/name "legacy" :block/title ""}]
                           {:db-sync/skip-tx-log? true})
              (storage/set-t! sql 1)
              (p/with-redefs [sync-checksum/<recompute-checksum-in-mode
                              (fn [_db _e2ee? signal]
                                (p/resolve started signal)
                                finish)]
                (let [pending (sync-handler/handle-http self request)]
                  (p/let [^js signal started
                          deleted (sync-handler/handle-http self reset)]
                    (is (= 200 (.-status deleted)))
                    (is (.-aborted signal))
                    (p/resolve finish "0000000000000001")
                    (p/let [response pending]
                      (is (= 409 (.-status response)))
                      (is (nil? (storage/get-checksum sql)))
                      (is (not (storage/verified-checksum? sql))))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest journal-pages-bound-utf8-and-confirm-only-complete-upload-runs-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            self #js {:sql sql :conn conn :schema-ready true}
            complete-id (random-uuid)
            split-id (random-uuid)
            payload (protocol/tx->transit [(apply str (repeat 140000 "同"))])
            empty-tx (protocol/tx->transit [])]
        (storage/append-tx! sql 1 empty-tx 0 :save-block complete-id)
        (doseq [t (range 2 5)]
          (storage/append-tx! sql t payload 0 :save-block split-id))
        (storage/append-tx! sql 5 empty-tx 0 :save-block nil)
        (storage/set-t! sql 5)
        (storage/set-checksum! sql "head-checksum")
        (let [{:keys [t head-t txs] :as first-page} (sync-handler/pull-response self 0)
              last-page (sync-handler/pull-response self t)]
          (is (= 3 t))
          (is (= 5 head-t))
          (is (= [1 2 3] (mapv :t txs)))
          (is (= [complete-id nil nil] (mapv :tx-id txs)))
          (is (not (contains? first-page :checksum)))
          (is (= 5 (:t last-page)))
          (is (= "head-checksum" (:checksum last-page)))
          (is (not (contains? last-page :head-t)))
          (is (= [4 5] (mapv :t (:txs last-page))))
          (is (= [split-id nil] (mapv :tx-id (:txs last-page))))
          (is (= empty-tx (get-in last-page [:txs 1 :tx]))))
        (let [oversize (protocol/tx->transit [(apply str (repeat 400000 "同"))])]
          (storage/append-tx! sql 6 oversize 0 :save-block nil)
          (storage/append-tx! sql 7 empty-tx 0 :save-block nil)
          (storage/set-t! sql 7)
          (let [response (sync-handler/pull-response self 5)]
            (is (= 6 (:t response)))
            (is (= [oversize] (mapv :tx (:txs response))))
            (is (= 7 (:head-t response)))))))))

(deftest temporal-projection-lazy-baseline-compression-and-stripped-payload-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            page-uuid (random-uuid)
            pre-block-uuid (random-uuid)
            new-block-uuid (random-uuid)
            long-title (str "\uFEFF" (apply str (repeat 40 "compressed-history-title-segment-")))
            now-ms (atom 1000000)]
        (with-redefs [common/now-ms (fn [] @now-ms)]
          ;; Seed a pre-existing page and block outside the tx log (as in snapshot import).
          (d/transact! conn [{:db/id -1 :block/uuid page-uuid :block/name "alpha" :block/title "Alpha"}
                             {:db/id -2 :block/uuid pre-block-uuid :block/title "before" :block/order "a0"
                              :block/page -1 :block/parent -1}]
                       {:db-sync/skip-tx-log? true})
          ;; Two rapid edits within 5 minutes coalesce into one checkpoint at t=1 (keeping v=0 baseline).
          (d/transact! conn [[:db/add [:block/uuid pre-block-uuid] :block/title "intermediate"]]
                       {:outliner-op :save-block :username "alice"})
          (swap! now-ms + 60000)
          (d/transact! conn [[:db/add [:block/uuid pre-block-uuid] :block/title long-title]]
                       {:outliner-op :save-block :username "alice"})
          ;; Advance past 5-minute window: creates a second checkpoint at t=3.
          (swap! now-ms + (* 6 60 1000))
          (d/transact! conn [[:db/add [:block/uuid pre-block-uuid] :block/title "after-2"]]
                       {:outliner-op :save-block :username "bob"})
          ;; Advance past 5-minute window: new plain block has no v=0 baseline and payload is nil.
          (swap! now-ms + (* 6 60 1000))
          (d/transact! conn [{:block/uuid new-block-uuid
                              :block/title "brand new"
                              :block/order "a1"
                              :block/page [:block/uuid page-uuid]
                              :block/parent [:block/uuid page-uuid]}]
                       {:outliner-op :insert-blocks})
          ;; Verify raw SQLite storage compressed the long title into a BLOB at coalesced version 1.
          (let [raw-row (first (common/get-sql-rows
                                (common/sql-exec sql
                                                 "select typeof(title) as title_type, payload from history_entity_version where uuid = ? and version = 1"
                                                 (str pre-block-uuid))))]
            (is (= "blob" (aget raw-row "title_type")))
            (is (nil? (aget raw-row "payload"))))
          ;; Verify projection rows returned over the wire are transparently decompressed & coalesced.
          (let [rows (storage/fetch-page-projection-rows sql (str page-uuid) 0)
                pre-rows (filterv #(= (str pre-block-uuid) (:uuid %)) rows)
                new-rows (filterv #(= (str new-block-uuid) (:uuid %)) rows)]
            (is (= [0 1 3] (mapv :version pre-rows)))
            (is (= ["before" long-title "after-2"] (mapv :title pre-rows)))
            (is (every? nil? (map :payload pre-rows)))
            (is (= [4] (mapv :version new-rows)))
            (is (= "brand new" (:title (first new-rows))))
            (is (nil? (:payload (first new-rows)))))
          ;; Verify 5-minute coalescing merged t=2 into t=1, keeping only [4 3 1] in tx_page.
          (let [versions (storage/fetch-page-history-versions sql (str page-uuid) 10 0 50)]
            (is (= [4 3 1] (mapv :t versions)))
            (is (= [nil "bob" "alice"] (mapv :username versions)))
            (is (= 0 (storage/fetch-page-baseline-version sql (str page-uuid) 1 0)))))))))

(deftest page-checkpoints-keep-contributors-and-root-baseline
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            a (random-uuid)
            b (random-uuid)
            child (random-uuid)
            now-ms (atom 1000000)]
        (with-redefs [common/now-ms (fn [] @now-ms)]
          (d/transact! conn [{:db/id -1 :block/uuid a :block/name "old" :block/title "Old"}
                             {:block/uuid b :block/name "b" :block/title "B"}
                             {:block/uuid child :block/title "start" :block/page -1 :block/parent -1}]
                       {:db-sync/skip-tx-log? true})
          (d/transact! conn [[:db/add [:block/uuid child] :block/title "edit"]] {:username "alice"})
          (swap! now-ms + 30000)
          (d/transact! conn [[:db/add [:block/uuid b] :block/title "B2"]] {:username "bob"})
          (let [versions #(storage/fetch-page-history-versions sql (str %) 2 0 10)]
            (is (= [[1 "alice" 1000000] [1 "bob" 1030000]]
                   (mapv (fn [page] ((juxt :t :username :created-at) (first (versions page)))) [a b]))))
          (swap! now-ms + 300000)
          (d/transact! conn [[:db/add [:block/uuid a] :block/title "New"]
                             [:db/add [:block/uuid a] :block/name "new"]])
          (let [titles (fn [after]
                         (->> (storage/fetch-page-projection-rows sql (str a) after)
                              (filter #(= (str a) (:uuid %)))
                              (mapv (juxt :version :title))))]
            (is (= [[0 "Old"] [3 "New"]] (titles 0) (titles 2))))
          (is (= 3 (storage/get-t sql))))))))

(deftest history-migration-retries-after-interrupted-backfill
  (with-memory-sql
    (fn [sql]
      (common/sql-exec sql "create table tx_page (t integer, page_uuid text, primary key (t, page_uuid))")
      (common/sql-exec sql "insert into tx_page values (7, 'page')")
      (let [exec (.-exec sql)]
        (set! (.-exec sql)
              (fn [q & args]
                (when (= q "update tx_page set contributor = t")
                  (throw (js/Error. "interrupted backfill")))
                (apply exec q args)))
        (storage/init-schema! sql)
        (set! (.-exec sql) exec)
        (is (empty? (common/get-sql-rows
                     (common/sql-exec sql "select 1 from pragma_table_info('tx_page') where name = 'contributor'"))))
        (is (storage/history-ready? sql))
        (is (= 7 (aget (first (common/get-sql-rows
                               (common/sql-exec sql "select contributor from tx_page where t = 7")))
                       "contributor")))))))

(deftest history-does-not-cross-an-untracked-master-write-or-snapshot
  (doseq [reset? [false true]]
    (with-memory-sql
      (fn [sql]
        (let [conn (storage/open-conn sql)
              page (random-uuid)]
          (d/transact! conn [{:block/uuid page :block/name "page" :block/title "Old"}])
          (storage/init-schema! sql)
          (is (storage/history-ready? sql))
          (when reset?
            (doseq [table ["kvs" "tx_log" "sync_meta"]]
              (common/sql-exec sql (str "delete from " table))))
          (let [t (if reset? 1 2)]
            (storage/append-tx! sql t "[]" (common/now-ms) nil nil)
            (storage/set-meta! sql :t t)
            (storage/init-schema! sql)
            (is (false? (storage/history-ready? sql)))
            (is (= t (storage/get-t sql)))))))))

(deftest history-ddl-failure-does-not-block-master-journal
  (with-memory-sql
    (fn [sql]
      (let [exec (.-exec sql)
            block-ddl (fn [q & args]
                        (when (.includes q "create table if not exists tx_page")
                          (throw (js/Error. "history DDL unavailable")))
                        (apply exec q args))]
        (set! (.-exec sql) block-ddl)
        (storage/init-schema! sql)
        (is (false? (storage/history-ready? sql)))
        (set! (.-exec sql) exec)
        (is (storage/history-ready? sql))
        (let [conn (storage/open-conn sql)]
          (common/sql-exec sql "create trigger fail_history before insert on history_entity_version begin select raise(rollback, 'unavailable'); end")
          (d/transact! conn [{:block/uuid (random-uuid) :block/title "First"}])
          (d/transact! conn [{:block/uuid (random-uuid) :block/title "Second"}])
          (is (= 2 (storage/get-t sql)))
          (is (= 2 (count (common/get-sql-rows (common/sql-exec sql "select tx from tx_log")))))
          (is (some? (storage/get-checksum sql)))
          (storage/init-schema! sql)
          (is (false? (storage/history-ready? sql))))))))

(deftest tx-page-tracks-ownership-not-references-and-handles-moves-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            page-a (random-uuid)
            page-b (random-uuid)
            tag-uuid (random-uuid)
            block-uuid (random-uuid)
            now-ms (atom 1000000)]
        (with-redefs [common/now-ms (fn [] @now-ms)]
          (d/transact! conn [{:db/id -1 :block/uuid page-a :block/name "a" :block/title "A"}
                             {:db/id -2 :block/uuid page-b :block/name "b" :block/title "B"}
                             {:db/id -3 :block/uuid tag-uuid :block/name "t" :block/title "T" :db/ident :user.class/T}]
                       {:db-sync/skip-tx-log? true})
          ;; Create a block on page A that references page B and tag T.
          (d/transact! conn [{:block/uuid block-uuid
                              :block/title "mentions [[B]] #T"
                              :block/order "a0"
                              :block/page [:block/uuid page-a]
                              :block/parent [:block/uuid page-a]
                              :block/refs [[:block/uuid page-b]]
                              :block/tags [[:block/uuid tag-uuid]]}]
                       {:outliner-op :insert-blocks})
          ;; Page B and Tag T must NOT get phantom timeline versions from being referenced.
          (is (= [1] (mapv :t (storage/fetch-page-history-versions sql (str page-a) 10 0 50))))
          (is (= [] (storage/fetch-page-history-versions sql (str page-b) 10 0 50)))
          (is (= [] (storage/fetch-page-history-versions sql (str tag-uuid) 10 0 50)))
          ;; Moving the block from A to B in a new 5-minute window touches both A and B.
          (swap! now-ms + (* 6 60 1000))
          (d/transact! conn [[:db/add [:block/uuid block-uuid] :block/page [:block/uuid page-b]]
                             [:db/add [:block/uuid block-uuid] :block/parent [:block/uuid page-b]]]
                       {:outliner-op :move-block})
          (is (= [2 1] (mapv :t (storage/fetch-page-history-versions sql (str page-a) 10 0 50))))
          (is (= [2] (mapv :t (storage/fetch-page-history-versions sql (str page-b) 10 0 50))))
          ;; Incremental fetch on page B after=1 carries in block's prior state at v=1 plus move at v=2.
          (let [{:keys [rows has-more next-after]}
                (storage/fetch-page-projection-page sql (str page-b) 1 2)]
            (is (false? has-more))
            (is (= 2 next-after))
            (is (= [1 2] (mapv :version rows)))
            (is (= [(str page-a) (str page-b)] (mapv :page-uuid rows)))))))))

(deftest temporal-prune-preserves-surviving-baseline-and-reclaims-expired-entities-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            page-uuid (random-uuid)
            keep-uuid (random-uuid)
            drop-uuid (random-uuid)
            step (* 6 60 1000)
            now-ms (atom step)]
        (with-redefs [common/now-ms (fn [] @now-ms)]
          (d/transact! conn [{:db/id -1 :block/uuid page-uuid :block/name "p" :block/title "P"}
                             {:db/id -2 :block/uuid keep-uuid :block/title "k0" :block/order "a0"
                              :block/page -1 :block/parent -1}
                             {:db/id -3 :block/uuid drop-uuid :block/title "d0" :block/order "a1"
                              :block/page -1 :block/parent -1}]
                       {:db-sync/skip-tx-log? true})
          ;; t=1: edit keep and drop
          (d/transact! conn [[:db/add [:block/uuid keep-uuid] :block/title "k1"]
                             [:db/add [:block/uuid drop-uuid] :block/title "d1"]])
          ;; t=2: edit keep again in next 5-minute window (will expire, must become surviving baseline!)
          (swap! now-ms + step)
          (d/transact! conn [[:db/add [:block/uuid keep-uuid] :block/title "k2"]])
          ;; t=3: edit keep after retention cutoff
          (swap! now-ms + (* 2 step))
          (d/transact! conn [[:db/add [:block/uuid keep-uuid] :block/title "k3"]])
          ;; Prune everything created before ts = 3 * step (cutoff version = 2).
          (let [cutoff-ms (* 3 step)]
            (storage/prune-history-before! sql cutoff-ms)
            ;; Forward tx_log is untouched.
            (is (= [1 2 3] (mapv :t (storage/fetch-tx-since sql 0))))
            ;; tx_page expired through t=2, keeping only t=3.
            (is (= [3] (mapv :t (storage/fetch-page-history-versions sql (str page-uuid) 10 cutoff-ms 50))))
            ;; keep-uuid retains ONLY v=2 ("k2", its promoted baseline) and v=3 ("k3"); v=0 and v=1 are gone.
            ;; drop-uuid had no changes > cutoff, so ALL its rows and edges are reclaimed.
            (let [rows (storage/fetch-page-projection-rows sql (str page-uuid) 0)
                  keep-rows (filterv #(= (str keep-uuid) (:uuid %)) rows)
                  drop-rows (filterv #(= (str drop-uuid) (:uuid %)) rows)]
              (is (= [2 3] (mapv :version keep-rows)))
              (is (= ["k2" "k3"] (mapv :title keep-rows)))
              (is (empty? drop-rows))
              (is (empty? (common/get-sql-rows
                           (common/sql-exec sql "select * from history_page_entity where uuid = ?" (str drop-uuid))))))))))))

(deftest temporal-projection-pagination-http-and-reset-cleanup-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [conn (storage/open-conn sql)
                  self #js {:sql sql :conn conn :schema-ready true :env #js {"DB" #js {}}}
                  page-uuid (random-uuid)
                  b1 (random-uuid)
                  b2 (random-uuid)
                  b3 (random-uuid)
                  step (* 6 60 1000)
                  now-ms (atom (- (common/now-ms) (* 3 step)))]
              (storage/set-meta! sql :snapshot-uploading? false)
              (with-redefs [common/now-ms (fn [] @now-ms)]
                (d/transact! conn [{:db/id -1 :block/uuid page-uuid :block/name "pg" :block/title "PG"}]
                             {:db-sync/skip-tx-log? true})
                (d/transact! conn [{:block/uuid b1 :block/title (.repeat "汉" 1100) :block/order "a0"
                                    :block/page [:block/uuid page-uuid] :block/parent [:block/uuid page-uuid]}])
                (swap! now-ms + step)
                (d/transact! conn [{:block/uuid b2 :block/title (.repeat "汉" 400) :block/order "a1"
                                    :block/page [:block/uuid page-uuid] :block/parent [:block/uuid page-uuid]}])
                (swap! now-ms + step)
                (d/transact! conn [{:block/uuid b3 :block/title "three" :block/order "a2"
                                    :block/page [:block/uuid page-uuid] :block/parent [:block/uuid page-uuid]}]))
              (let [page (storage/fetch-page-projection-page sql (str page-uuid) 0 3 {:max-bytes 4096})]
                (is (:has-more page))
                (is (= [1] (mapv :version (:rows page)))))
              (p/with-redefs [common/<d1-all (fn [_ _ & _] (p/resolved #js [#js {:graph_ready_for_use 1 :graph_e2ee 0}]))]
                (p/let [r1 (sync-handler/handle-http
                            self (js/Request. (str "http://localhost/sync/graph-1/history/page-projection?page=" page-uuid "&after=0&limit=2")))
                        raw1 (.text r1)
                        body1 (js->clj (js/JSON.parse raw1) :keywordize-keys true)
                        r2 (sync-handler/handle-http
                            self (js/Request. (str "http://localhost/sync/graph-1/history/page-projection?page=" page-uuid "&after=" (:next-after body1) "&limit=2")))
                        raw2 (.text r2)
                        body2 (js->clj (js/JSON.parse raw2) :keywordize-keys true)
                        re (sync-handler/handle-http
                            self (js/Request. (str "http://localhost/sync/graph-1/history/entity-projection?after=0&uuid=" b2)))
                        rawe (.text re)
                        body-e (js->clj (js/JSON.parse rawe) :keywordize-keys true)
                        rp (sync-handler/handle-http
                            self (js/Request. (str "http://localhost/sync/graph-1/history/page?page=" page-uuid)))
                        rawp (.text rp)
                        body-p (js->clj (js/JSON.parse rawp) :keywordize-keys true)
                        last-page (sync-handler/handle-http
                                   self (js/Request. (str "http://localhost/sync/graph-1/history/page?page="
                                                          page-uuid "&before=0&limit=1")))
                        last-body (.json last-page)]
                  (is (= 0 (aget last-body "baseline-version")))
                  (is (= 200 (.-status r1) (.-status r2) (.-status re) (.-status rp)))
                  (is (= 3 (:head-version body-p)))
                  (is (= 3 (:open-version body1) (:open-version body2) (:open-version body-e)))
                  (is (true? (:has-more body1)))
                  (is (= 2 (:next-after body1)))
                  (is (= [1 2] (mapv :version (:rows body1))))
                  (is (false? (:has-more body2)))
                  (is (= 3 (:next-after body2)))
                  (is (= [3] (mapv :version (:rows body2))))
                  (is (= [2] (mapv :version (:rows body-e))))
                  (is (= [3 2 1] (mapv :t (:versions body-p))))
                  ;; Reset clears all history tables.
                  (storage/clear-history-tables! sql)
                  (is (empty? (storage/fetch-page-projection-rows sql (str page-uuid) 0)))
                  (is (empty? (storage/fetch-page-history-versions sql (str page-uuid) 10 0 50))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest entity-history-projection-rechecks-history-after-admission-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [conn (storage/open-conn sql)
                  self #js {:sql sql :conn conn :schema-ready true}
                  page-uuid (random-uuid)
                  block-uuid (random-uuid)]
              (d/transact! conn [{:db/id -1 :block/uuid page-uuid :block/name "pg" :block/title "PG"}
                                 {:db/id -2 :block/uuid block-uuid :block/title "projected" :block/order "a0"
                                  :block/page -1 :block/parent -1}])
              (common/sql-exec sql "create trigger fail_history before insert on history_entity_version begin select raise(rollback, 'unavailable'); end")
              (is (storage/history-ready? sql))
              (let [pending (sync-handler/handle-http
                             self (js/Request. (str "http://localhost/sync/graph-1/history/entity-projection?after=0&uuid=" block-uuid)))]
                (d/transact! conn [[:db/add [:block/uuid block-uuid] :block/title "unprojected"]])
                (is (= 2 (storage/get-t sql)))
                (is (false? (storage/history-ready? sql)))
                (p/let [response pending]
                  (is (= 503 (.-status response))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest pull-http-json-serializes-tx-id-as-string-and-round-trips-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (let [conn (storage/open-conn sql)
                   self #js {:sql sql :conn conn :schema-ready true}
                   tx-id (random-uuid)
                   entry {:tx-id tx-id :outliner-op :save-block
                          :tx (protocol/tx->transit [{:block/uuid (random-uuid)
                                                      :block/title "user content"}])}
                   request (js/Request. "http://localhost/sync/graph-1/pull?graph-id=graph-1&since=0"
                                        #js {:method "GET"})
                   url (js/URL. (.-url request))]
               (-> (p/with-redefs [ws/broadcast! (fn [& _] nil)]
                     (p/let [_ (sync-handler/handle-tx-batch! self nil [entry] 0)
                             resp (sync-handler/handle {:self self
                                                        :request request
                                                        :url url
                                                        :route {:handler :sync/pull}})
                             text (.text resp)
                             parsed (js/JSON.parse text)
                             raw-tx (aget parsed "txs" 0)
                             raw-tx-id (aget raw-tx "tx-id")
                             body (js->clj parsed :keywordize-keys true)
                             coerced ((get db-sync-schema/http-response-coercers :sync/pull) body)]
                       (is (= 200 (.-status resp)))
                       (is (string? raw-tx-id)
                           (str "serialized /pull txs[].tx-id must be a UUID string, got "
                                (js/JSON.stringify raw-tx-id)))
                       (is (= (str tx-id) raw-tx-id))
                       (is (= "save-block" (aget raw-tx "outliner-op")))
                       (is (uuid? (get-in coerced [:txs 0 :tx-id])))
                       (is (= tx-id (get-in coerced [:txs 0 :tx-id])))
                       (is (= :save-block (get-in coerced [:txs 0 :outliner-op])))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest tx-batch-http-json-serializes-reject-uuids-as-strings-test
  (async done
         (let [success-tx-id (random-uuid)
               failed-tx-id (random-uuid)
               missing-uuid (random-uuid)
               resp (http/json-response :sync/tx-batch
                                        {:type "tx/reject"
                                         :reason "db transact failed"
                                         :t 3
                                         :success-tx-ids [success-tx-id]
                                         :failed-tx-id failed-tx-id
                                         :missing-block-uuids [missing-uuid]})]
           (-> (p/let [text (.text resp)
                       parsed (js/JSON.parse text)
                       body (js->clj parsed :keywordize-keys true)
                       coerced ((get db-sync-schema/http-response-coercers :sync/tx-batch) body)]
                 (is (= 200 (.-status resp)))
                 (is (string? (aget (aget parsed "success-tx-ids") 0)))
                 (is (= (str success-tx-id) (aget (aget parsed "success-tx-ids") 0)))
                 (is (string? (aget parsed "failed-tx-id")))
                 (is (= (str failed-tx-id) (aget parsed "failed-tx-id")))
                 (is (string? (aget (aget parsed "missing-block-uuids") 0)))
                 (is (= (str missing-uuid) (aget (aget parsed "missing-block-uuids") 0)))
                 (is (= [success-tx-id] (:success-tx-ids coerced)))
                 (is (= failed-tx-id (:failed-tx-id coerced)))
                 (is (= [missing-uuid] (:missing-block-uuids coerced))))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest failed-journal-migration-does-not-mark-schema-ready-test
  (with-memory-sql
    (fn [sql]
      (common/sql-exec sql "create table kvs (addr INTEGER primary key, content TEXT, addresses JSON)")
      (common/sql-exec sql "create table sync_meta (key TEXT primary key, value TEXT)")
      (common/sql-exec sql "create table tx_log (t INTEGER primary key, tx TEXT not null, created_at INTEGER, outliner_op TEXT)")
      (let [self #js {:sql sql :schema-ready false}
            original-exec (.-exec sql)
            injected-error (js/Error. "Injected migration write failure")]
        (set! (.-exec sql) (fn [query & args]
                            (if (= query "alter table tx_log add column tx_id TEXT")
                              (throw injected-error)
                              (.apply original-exec sql (to-array (cons query args))))))
        (let [result (try (sync-handler/t-now self)
                          :ok
                          (catch :default error error))]
          (is (identical? injected-error result))
          (is (not (true? (.-schema-ready self)))))
        (set! (.-exec sql) original-exec)
        (is (= 0 (sync-handler/t-now self)))
        (is (true? (.-schema-ready self)))))))

(defn- semantic-json-request [path method body]
  (js/Request. (str "http://localhost" path)
               (clj->js (cond-> {:method method
                                 :headers {"content-type" "application/json"}}
                          body (assoc :body (js/JSON.stringify (clj->js body)))))))

(defn- json-body [response]
  (p/let [text (.text response)]
    (js->clj (js/JSON.parse text) :keywordize-keys true)))

(deftest handle-http-answers-500-when-an-async-route-fails-test
  (async done
         (let [request (js/Request. "http://localhost/sync/graph-1/tx/batch"
                                    #js {:method "POST" :body "not json"})]
           (-> (p/let [response (sync-handler/handle-http #js {} request)
                       body (json-body response)]
                 (is (= 500 (.-status response)))
                 (is (= "server error" (:error body)))
                 (is (= #{:error} (set (keys body)))))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str "handle-http rejected: " error))
                          (done)))))))

(deftest semantic-create-page-delegates-to-outliner-and-broadcasts-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [self #js {:sql sql :conn (storage/open-conn sql) :schema-ready true}
                   calls (atom [])
                   broadcasts (atom [])
                   page-id (random-uuid)
                   request (semantic-json-request "/semantic/pages?graph-id=graph-1" "POST" {:title "Inbox"})]
               (-> (p/with-redefs [outliner-page/create! (fn [conn title opts]
                                                           (swap! calls conj [conn title opts])
                                                           [title page-id])
                                   ws/broadcast! (fn [_ sender message]
                                                   (swap! broadcasts conj [sender message]))]
                     (p/let [response (sync-handler/handle-http self request)
                             body (json-body response)]
                       (is (= 201 (.-status response)))
                       (is (= "Inbox" (:title body)))
                       (is (= (str page-id) (:uuid body)))
                       (is (= 1 (count @calls)))
                       (is (= "Inbox" (second (first @calls))))
                       (is (= 1 (count @broadcasts)))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-delete-page-delegates-to-outliner-and-broadcasts-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [self #js {:sql sql :conn (storage/open-conn sql) :schema-ready true}
                   page-id (random-uuid)
                   _ (d/transact! (.-conn self) [{:db/ident :logseq.class/Page}
                                                  {:block/uuid page-id :block/name "inbox" :block/title "Inbox"
                                                   :block/tags :logseq.class/Page}])
                   calls (atom [])
                   broadcasts (atom [])
                   request (semantic-json-request (str "/semantic/pages/" page-id "?graph-id=graph-1") "DELETE" nil)]
               (-> (p/with-redefs [outliner-page/delete! (fn [conn id]
                                                           (swap! calls conj [conn id]))
                                   ws/broadcast! (fn [_ sender message]
                                                   (swap! broadcasts conj [sender message]))]
                     (p/let [response (sync-handler/handle-http self request)]
                       (is (= 204 (.-status response)))
                       (is (= [[(.-conn self) page-id]] @calls))
                       (is (= 1 (count @broadcasts)))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-block-write-routes-delegate-to-outliner-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [self #js {:sql sql :conn (storage/open-conn sql) :schema-ready true}
                   page-id (random-uuid)
                   block-id (random-uuid)
                   reference-id (random-uuid)
                   created-reference-id (random-uuid)
                   _ (d/transact! (.-conn self) [{:db/ident :logseq.class/Page}
                                                  {:block/uuid page-id :block/name "page" :block/title "Page"
                                                   :block/tags :logseq.class/Page}
                                                  {:block/uuid reference-id :block/name "reference" :block/title "Reference"
                                                   :block/tags :logseq.class/Page}
                                                  {:block/uuid block-id :block/title "Existing"
                                                   :block/page [:block/uuid page-id]
                                                   :block/parent [:block/uuid page-id]
                                                   :block/order "a0"}])
                   calls (atom [])
                   requests [(semantic-json-request (str "/semantic/blocks/" page-id "/children?graph-id=graph-1") "POST"
                                                    {:position "append"
                                                     :blocks [{:title (str "New block links to [[Reference]], [[New Reference]], and [["
                                                                           block-id "]]")
                                                               :children [{:title "Nested block links to [[Reference]]"}]}]})
                             (semantic-json-request (str "/semantic/blocks/" block-id "?graph-id=graph-1") "PATCH"
                                                    {:title "Edited block links to [[Reference]]"})
                             (semantic-json-request (str "/semantic/blocks/" block-id "?graph-id=graph-1") "DELETE" nil)]]
               (-> (p/with-redefs [outliner-core/insert-blocks! (fn [_ blocks target opts]
                                                                  (swap! calls conj [:insert blocks target opts])
                                                                  {:tx-data []})
                                   outliner-core/save-block! (fn [_ block & opts]
                                                               (swap! calls conj [:save block opts])
                                                               {:tx-data []})
                                   outliner-core/delete-blocks! (fn [_ blocks opts]
                                                                 (swap! calls conj [:delete blocks opts])
                                                                 {:tx-data []})
                                   outliner-page/create! (fn [conn title _]
                                                           (d/transact! conn [{:block/uuid created-reference-id
                                                                              :block/name "new reference"
                                                                              :block/title title
                                                                              :block/tags :logseq.class/Page}])
                                                           [title created-reference-id])
                                   ws/broadcast! (fn [& _] nil)]
                     (p/let [responses (p/all (map #(sync-handler/handle-http self %) requests))
                              insert-body (json-body (first responses))]
                       (is (= [201 200 204] (mapv #(.-status %) responses)))
                       (is (uuid? (some-> (get-in insert-body [:blocks 0 :children 0 :uuid]) uuid)))
                       (let [[[_ inserted-blocks _ _] [_ nested-blocks _ _]] (filter #(= :insert (first %)) @calls)
                             [_ saved-block _] (first (filter #(= :save (first %)) @calls))
                             expected-refs #{reference-id created-reference-id block-id}]
                         (is (= (str "New block links to [[" reference-id "]], [[" created-reference-id
                                     "]], and [[" block-id "]]")
                                (:block/title (first inserted-blocks))))
                         (is (= (set (map #(vector :block/uuid %) expected-refs))
                                (set (:block/refs (first inserted-blocks)))))
                         (is (= (str "Nested block links to [[" reference-id "]]")
                                (:block/title (first nested-blocks))))
                         (is (= #{[:block/uuid reference-id]} (set (:block/refs (first nested-blocks)))))
                         (is (= (str "Edited block links to [[" reference-id "]]")
                                (:block/title saved-block)))
                         (is (= #{[:block/uuid reference-id]} (set (:block/refs saved-block)))))
                       (is (= #{:insert :save :delete} (set (map first @calls))))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-read-routes-return-pages-page-tree-and-search-results-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (storage/open-conn sql)
                   page-id (random-uuid)
                   block-id (random-uuid)
                   child-id (random-uuid)
                   hidden-id (random-uuid)
                   second-root-id (random-uuid)
                   _ (d/transact! conn [{:db/ident :logseq.class/Page}
                                        {:block/uuid page-id
                                         :block/name "inbox"
                                         :block/title "Inbox"
                                         :block/tags :logseq.class/Page}
                                        {:block/uuid block-id
                                         :block/title "Review roadmap"
                                         :block/page [:block/uuid page-id]
                                         :block/parent [:block/uuid page-id]
                                         :block/order "a0"}
                                        {:block/uuid child-id
                                         :block/title "Child block"
                                         :block/page [:block/uuid page-id]
                                         :block/parent [:block/uuid block-id]
                                         :block/order "a0"}
                                        {:block/uuid hidden-id
                                         :block/title "Hidden roadmap"
                                         :logseq.property/hide? true
                                         :block/page [:block/uuid page-id]
                                         :block/parent [:block/uuid page-id]
                                         :block/order "00"}
                                        {:block/uuid second-root-id
                                         :block/title "Second root"
                                         :block/page [:block/uuid page-id]
                                         :block/parent [:block/uuid page-id]
                                         :block/order "a1"}])
                   self #js {:sql sql :conn conn :schema-ready true}
                   requests [(semantic-json-request "/semantic/pages?graph-id=graph-1" "GET" nil)
                             (semantic-json-request (str "/semantic/pages/" page-id "/blocks?graph-id=graph-1&limit=1") "GET" nil)
                             (semantic-json-request "/semantic/search?graph-id=graph-1&q=roadmap&types=blocks" "GET" nil)
                             (semantic-json-request "/semantic/search?graph-id=graph-1&q=roadmap" "GET" nil)
                             (semantic-json-request "/semantic/search?graph-id=graph-1&q=roadmap&types=" "GET" nil)]]
               (-> (p/let [responses (p/all (map #(sync-handler/handle-http self %) requests))
                            bodies (p/all (map json-body responses))]
                     (is (= [200 200 200 200 200] (mapv #(.-status %) responses)) (pr-str bodies))
                     (is (= "Inbox" (get-in bodies [0 :blocks 0 :title])))
                     (is (= "Review roadmap" (get-in bodies [1 :blocks 0 :title])))
                     (is (= "Child block" (get-in bodies [1 :blocks 0 :children 0 :title])))
                     (is (string? (get-in bodies [1 :next-cursor])))
                     (doseq [index [2 3 4]]
                       (is (= (str block-id) (get-in bodies [index :results 0 :uuid])))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-page-blocks-only-expands-paginated-roots-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (storage/open-conn sql)
                   page-id (random-uuid)
                   root-a-id (random-uuid)
                   root-b-id (random-uuid)
                   child-a-id (random-uuid)
                   child-b-id (random-uuid)
                   _ (d/transact! conn [{:db/ident :logseq.class/Page}
                                        {:block/uuid page-id
                                         :block/name "inbox"
                                         :block/title "Inbox"
                                         :block/tags :logseq.class/Page}
                                        {:block/uuid root-a-id
                                         :block/title "Root A"
                                         :block/page [:block/uuid page-id]
                                         :block/parent [:block/uuid page-id]
                                         :block/order "a0"}
                                        {:block/uuid child-a-id
                                         :block/title "Child A"
                                         :block/page [:block/uuid page-id]
                                         :block/parent [:block/uuid root-a-id]
                                         :block/order "a0"}
                                        {:block/uuid root-b-id
                                         :block/title "Root B"
                                         :block/page [:block/uuid page-id]
                                         :block/parent [:block/uuid page-id]
                                         :block/order "b0"}
                                        {:block/uuid child-b-id
                                         :block/title "Child B"
                                         :block/page [:block/uuid page-id]
                                         :block/parent [:block/uuid root-b-id]
                                         :block/order "a0"}])
                   url (js/URL. (str "https://example.test/semantic/pages/" page-id
                                    "/blocks?graph-id=graph-1&limit=1"))
                   response (#'semantic-handler/paginated-page-blocks-response
                             @conn
                             (d/entity @conn [:block/uuid page-id])
                             url)]
               (-> (p/let [body (json-body response)]
                       (is (= 200 (.-status response)))
                       (is (= 1 (count (:blocks body))))
                       (is (= (str root-a-id) (get-in body [:blocks 0 :uuid])))
                       (is (= "Child A" (get-in body [:blocks 0 :children 0 :title])))
                       (is (string? (:next-cursor body))))
                     (p/then (fn [] (done)))
                     (p/catch (fn [error]
                                (is false (str error))
                                (done)))))))))

(deftest semantic-search-results-remain-lazy-before-pagination-test
  (with-memory-sql
    (fn [sql]
      (storage/init-schema! sql)
      (let [conn (storage/open-conn sql)]
        (d/transact! conn [{:db/ident :logseq.class/Page}
                           {:block/uuid (random-uuid)
                            :block/title "Roadmap one"
                            :block/tags :logseq.class/Page}
                           {:block/uuid (random-uuid)
                            :block/title "Roadmap two"
                            :block/tags :logseq.class/Page}])
        (is (not (vector? (#'semantic-handler/search-results @conn "roadmap" "blocks"))))))))

(deftest semantic-move-blocks-moves-all-addressed-blocks-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (storage/open-conn sql)
                   page-id (random-uuid)
                   block-ids [(random-uuid) (random-uuid)]
                   target-id (random-uuid)
                   _ (d/transact! conn
                                  (into [{:db/ident :logseq.class/Page}
                                         {:block/uuid page-id :block/name "page" :block/title "Page"
                                          :block/tags :logseq.class/Page}]
                                        (map-indexed
                                         (fn [index block-id]
                                           {:block/uuid block-id
                                            :block/title (str "Block " index)
                                            :block/page [:block/uuid page-id]
                                            :block/parent [:block/uuid page-id]
                                            :block/order (str "a" index)})
                                         (conj block-ids target-id))))
                   self #js {:sql sql :conn conn :schema-ready true}
                   calls (atom [])
                   valid-request (semantic-json-request "/semantic/block-moves?graph-id=graph-1" "POST"
                                                        {:block-ids (mapv str block-ids)
                                                         :target-id (str target-id)
                                                         :position "last-child"})
                   missing-request (semantic-json-request "/semantic/block-moves?graph-id=graph-1" "POST"
                                                          {:block-ids [(str (random-uuid))]
                                                           :target-id (str target-id)
                                                           :position "last-child"})]
               (-> (p/with-redefs [outliner-core/move-blocks! (fn [_ blocks target opts]
                                                                (swap! calls conj [blocks target opts]))
                                   ws/broadcast! (fn [& _] nil)]
                     (p/let [valid-response (sync-handler/handle-http self valid-request)
                              valid-body (json-body valid-response)
                              missing-response (sync-handler/handle-http self missing-request)]
                       (is (= 200 (.-status valid-response)))
                       (is (= (mapv str block-ids) (:uuids valid-body)))
                       (is (= 400 (.-status missing-response)))
                       (is (= 1 (count @calls)))
                       (let [[blocks target opts] (first @calls)]
                         (is (= block-ids (mapv :block/uuid blocks)))
                         (is (= target-id (:block/uuid target)))
                         (is (= {:sibling? false :bottom? true} opts)))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-move-blocks-resolves-sibling-positions-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (storage/open-conn sql)
                   page-id (random-uuid)
                   child-id (random-uuid)
                   [id-0 id-1 id-2 :as block-ids] [(random-uuid) (random-uuid) (random-uuid)]
                   _ (d/transact! conn
                                  (into [{:db/ident :logseq.class/Page}
                                         {:block/uuid page-id :block/name "page" :block/title "Page"
                                          :block/tags :logseq.class/Page}]
                                        (map-indexed
                                         (fn [index block-id]
                                           {:block/uuid block-id
                                            :block/title (str "Block " index)
                                            :block/page [:block/uuid page-id]
                                            :block/parent [:block/uuid page-id]
                                            :block/order (str "a" index)})
                                         block-ids)))
                   _ (d/transact! conn [{:block/uuid child-id
                                         :block/title "Child"
                                         :block/page [:block/uuid page-id]
                                         :block/parent [:block/uuid id-1]
                                         :block/order "a0"}])
                   self #js {:sql sql :conn conn :schema-ready true}
                   calls (atom [])
                   move-request (fn [block-id target-id position]
                                  (semantic-json-request "/semantic/block-moves?graph-id=graph-1" "POST"
                                                         {:block-ids [(str block-id)]
                                                          :target-id (str target-id)
                                                          :position position}))]
               (-> (p/with-redefs [outliner-core/move-blocks! (fn [_ blocks target opts]
                                                                (swap! calls conj [(mapv :block/uuid blocks)
                                                                                   (:block/uuid target)
                                                                                   opts]))
                                   ws/broadcast! (fn [& _] nil)]
                     (p/let [before-middle (sync-handler/handle-http self (move-request id-2 id-1 "before"))
                             before-first (sync-handler/handle-http self (move-request id-2 id-0 "before"))
                             after (sync-handler/handle-http self (move-request id-0 id-1 "after"))
                             before-page (sync-handler/handle-http self (move-request id-0 page-id "before"))
                             ;; The target becomes a descendant while the request body is pending.
                             before-child (let [request (move-request id-0 child-id "before")
                                                response (semantic-handler/handle
                                                          {:self self :request request :url (js/URL. (.-url request))
                                                           :route {:handler :semantic/blocks-move}})]
                                            (d/transact! conn [[:db/add [:block/uuid child-id]
                                                                :block/parent [:block/uuid id-0]]])
                                            response)
                             after-page (sync-handler/handle-http self (move-request id-0 page-id "after"))]
                       (is (= [200 200 200 400 400 400]
                              (mapv #(.-status %) [before-middle before-first after before-page after-page before-child])))
                       (is (= [[[id-2] id-0 {:sibling? true}]
                               [[id-2] page-id {:sibling? false :top? true}]
                               [[id-0] id-1 {:sibling? true}]]
                              @calls)
                           "before moves after the target's left sibling, or to the top of its parent")))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-collection-routes-use-cursor-pagination-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (storage/open-conn sql)
                   pages (mapv (fn [title]
                                 {:block/uuid (random-uuid)
                                  :block/name (string/lower-case title)
                                  :block/title title
                                  :block/tags :logseq.class/Page})
                               ["Alpha" "中文页面" "日本語ページ"])
                   _ (d/transact! conn (into [{:db/ident :logseq.class/Page}] pages))
                   self #js {:sql sql :conn conn :schema-ready true}
                   first-request (semantic-json-request "/semantic/pages?graph-id=graph-1&limit=2" "GET" nil)]
               (-> (p/let [first-response (sync-handler/handle-http self first-request)
                            first-body (json-body first-response)
                            cursor (:next-cursor first-body)
                            second-response (sync-handler/handle-http
                                             self
                                             (semantic-json-request
                                              (str "/semantic/pages?graph-id=graph-1&limit=2&cursor="
                                                   (js/encodeURIComponent cursor))
                                              "GET" nil))
                            second-body (json-body second-response)]
                     (is (= 2 (count (:blocks first-body))))
                     (is (string? cursor))
                     (is (= 1 (count (:blocks second-body))))
                     (is (= #{"Alpha" "中文页面" "日本語ページ"}
                            (set (map :title (concat (:blocks first-body) (:blocks second-body))))))
                     (is (nil? (:next-cursor second-body))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-list-routes-filter-by-created-and-updated-time-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   old-page-id (random-uuid)
                   new-page-id (random-uuid)
                   target-tag-id (random-uuid)
                   old-tag-id (random-uuid)
                   new-tag-id (random-uuid)
                   old-property-id (random-uuid)
                   new-property-id (random-uuid)
                   old-object-id (random-uuid)
                   new-object-id (random-uuid)
                   old-task-id (random-uuid)
                   new-task-id (random-uuid)
                   _ (d/transact!
                      conn
                      [{:block/uuid old-page-id :block/name "old timed page" :block/title "Old timed page"
                        :block/tags :logseq.class/Page :block/created-at 1000 :block/updated-at 1000}
                       {:block/uuid new-page-id :block/name "new timed page" :block/title "New timed page"
                        :block/tags :logseq.class/Page :block/created-at 3000 :block/updated-at 3000}
                       {:db/ident :user.class/TimeTarget :block/uuid target-tag-id
                        :block/name "time target" :block/title "Time target"
                        :block/tags :logseq.class/Tag :block/created-at 3000 :block/updated-at 3000}
                       {:db/ident :user.class/OldTimed :block/uuid old-tag-id
                        :block/name "old timed tag" :block/title "Old timed tag"
                        :block/tags :logseq.class/Tag :block/created-at 1000 :block/updated-at 1000}
                       {:db/ident :user.class/NewTimed :block/uuid new-tag-id
                        :block/name "new timed tag" :block/title "New timed tag"
                        :block/tags :logseq.class/Tag :block/created-at 3000 :block/updated-at 3000}
                       {:db/ident :user.property/old-timed :block/uuid old-property-id
                        :block/name "old timed property" :block/title "Old timed property"
                        :block/tags :logseq.class/Property :logseq.property/type :default
                        :db/cardinality :db.cardinality/one :block/created-at 1000 :block/updated-at 1000}
                       {:db/ident :user.property/new-timed :block/uuid new-property-id
                        :block/name "new timed property" :block/title "New timed property"
                        :block/tags :logseq.class/Property :logseq.property/type :default
                        :db/cardinality :db.cardinality/one :block/created-at 3000 :block/updated-at 3000}
                       {:block/uuid old-object-id :block/title "Old timed object"
                        :block/page [:block/uuid old-page-id] :block/parent [:block/uuid old-page-id]
                        :block/order "a0" :block/tags :user.class/TimeTarget
                        :block/created-at 1000 :block/updated-at 1000}
                       {:block/uuid new-object-id :block/title "New timed object"
                        :block/page [:block/uuid new-page-id] :block/parent [:block/uuid new-page-id]
                        :block/order "a0" :block/tags :user.class/TimeTarget
                        :block/created-at 3000 :block/updated-at 3000}
                       {:block/uuid old-task-id :block/title "Old timed task"
                        :block/page [:block/uuid old-page-id] :block/parent [:block/uuid old-page-id]
                        :block/order "a1" :block/tags :logseq.class/Task
                        :logseq.property/status :logseq.property/status.todo
                        :block/created-at 1000 :block/updated-at 1000}
                       {:block/uuid new-task-id :block/title "New timed task"
                        :block/page [:block/uuid new-page-id] :block/parent [:block/uuid new-page-id]
                        :block/order "a1" :block/tags :logseq.class/Task
                        :logseq.property/status :logseq.property/status.todo
                        :block/created-at 3000 :block/updated-at 3000}])
                   self #js {:sql sql :conn conn :schema-ready true}
                   paths [(str "/semantic/pages?graph-id=graph-1&created-after=2000")
                          (str "/semantic/tasks?graph-id=graph-1&updated-after=2000")
                          (str "/semantic/tags?graph-id=graph-1&created-after=2000")
                          (str "/semantic/tags/" target-tag-id "/objects?graph-id=graph-1&updated-after=2000")
                          (str "/semantic/properties?graph-id=graph-1&created-after=2000")
                          (str "/semantic/search?graph-id=graph-1&q=timed&types=blocks&updated-after=2000")]
                   keys [:blocks :tasks :tags :objects :properties :results]]
               (-> (p/let [responses (p/all (map #(sync-handler/handle-http
                                                   self (semantic-json-request % "GET" nil)) paths))
                            bodies (p/all (map json-body responses))
                            invalid-response (sync-handler/handle-http
                                              self (semantic-json-request
                                                    "/semantic/pages?graph-id=graph-1&created-after=week"
                                                    "GET" nil))]
                     (is (= [200 200 200 200 200 200] (mapv #(.-status %) responses)))
                     (doseq [[body response-key] (map vector bodies keys)]
                       (let [titles (set (map :title (get body response-key)))]
                         (is (some #(string/starts-with? % "New timed") titles)
                             (str response-key " " titles))
                         (is (not-any? #(string/starts-with? % "Old timed") titles)
                             (str response-key " " titles))))
                     (is (= 400 (.-status invalid-response))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-collection-route-rejects-invalid-cursor-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [self #js {:sql sql :conn (storage/open-conn sql) :schema-ready true}
                   request (semantic-json-request "/semantic/pages?graph-id=graph-1&cursor=not-a-cursor" "GET" nil)]
               (-> (p/let [response (sync-handler/handle-http self request)
                            body (json-body response)]
                     (is (= 400 (.-status response)))
                     (is (= "invalid cursor" (:error body))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-reverse-reference-routes-use-indexed-pagination-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (storage/open-conn sql)
                   page-id (random-uuid)
                   tag-id (random-uuid)
                   hidden-id (random-uuid)
                   block-ids [(random-uuid) (random-uuid)]
                   _ (d/transact! conn [{:db/ident :logseq.class/Page}
                                        {:db/ident :logseq.class/Tag}
                                        {:block/uuid page-id :block/name "target" :block/title "Target"
                                         :block/tags :logseq.class/Page}
                                        {:block/uuid tag-id :block/name "project" :block/title "Project"
                                         :block/tags :logseq.class/Tag}
                                        {:block/uuid hidden-id :block/title "Hidden"
                                         :logseq.property/hide? true
                                         :block/tags [:block/uuid tag-id]
                                         :block/refs [:block/uuid page-id]}
                                        {:block/uuid (first block-ids) :block/title "Alpha"
                                         :block/tags [:block/uuid tag-id]
                                         :block/refs [:block/uuid page-id]}
                                        {:block/uuid (second block-ids) :block/title "Beta"
                                         :block/tags [:block/uuid tag-id]
                                         :block/refs [:block/uuid page-id]}])
                   self #js {:sql sql :conn conn :schema-ready true}
                   requests [(semantic-json-request
                              (str "/semantic/tags/" tag-id "/objects?graph-id=graph-1&limit=1") "GET" nil)
                             (semantic-json-request
                              (str "/semantic/pages/" page-id "/references?graph-id=graph-1&limit=1") "GET" nil)]]
               (-> (p/let [responses (p/all (map #(sync-handler/handle-http self %) requests))
                            bodies (p/all (map json-body responses))]
                     (is (= [200 200] (mapv #(.-status %) responses)))
                     (is (= ["Alpha"] (mapv :title (:objects (first bodies)))))
                     (is (= ["Alpha"] (mapv :title (:references (second bodies)))))
                     (is (every? string? (map :next-cursor bodies))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-collection-route-rejects-invalid-cursor-element-types-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [self #js {:sql sql :conn (storage/open-conn sql) :schema-ready true}
                   cursor (js/btoa (js/JSON.stringify #js ["a" #js {}]))
                   request (semantic-json-request
                            (str "/semantic/pages?graph-id=graph-1&cursor=" (js/encodeURIComponent cursor))
                            "GET" nil)]
               (-> (p/let [response (sync-handler/handle-http self request)
                            body (json-body response)]
                     (is (= 400 (.-status response)))
                     (is (= "invalid cursor" (:error body))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-page-routes-exclude-tags-and-properties-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (storage/open-conn sql)
                   page-id (random-uuid)
                   tag-id (random-uuid)
                   property-id (random-uuid)
                   _ (d/transact! conn [{:db/ident :logseq.class/Page}
                                        {:db/ident :logseq.class/Tag}
                                        {:db/ident :logseq.class/Property}
                                        {:block/uuid page-id :block/name "page" :block/title "Page"
                                         :block/tags :logseq.class/Page}
                                        {:block/uuid tag-id :block/name "tag" :block/title "Tag"
                                         :block/tags :logseq.class/Tag}
                                        {:block/uuid property-id :block/name "property" :block/title "Property"
                                         :block/tags :logseq.class/Property}])
                   self #js {:sql sql :conn conn :schema-ready true}
                   requests [(semantic-json-request "/semantic/pages?graph-id=graph-1" "GET" nil)
                             (semantic-json-request (str "/semantic/pages/" tag-id "?graph-id=graph-1") "GET" nil)
                             (semantic-json-request (str "/semantic/pages/" property-id "?graph-id=graph-1") "GET" nil)]]
               (-> (p/let [responses (p/all (map #(sync-handler/handle-http self %) requests))
                            list-body (json-body (first responses))]
                     (is (= [200 404 404] (mapv #(.-status %) responses)))
                     (is (= ["Page"] (mapv :title (:blocks list-body)))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-set-block-property-resolves-class-values-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   page-id (random-uuid)
                   block-ids (repeatedly 4 random-uuid)
                   task (d/entity @conn :logseq.class/Task)
                   tags-property (d/entity @conn :block/tags)
                   _ (d/transact! conn
                                  (into [{:block/uuid page-id :block/name "page" :block/title "Page"
                                          :block/tags :logseq.class/Page
                                          :block/created-at 1 :block/updated-at 1}]
                                        (map-indexed
                                         (fn [index block-id]
                                           {:block/uuid block-id :block/title (str "Block " index)
                                            :block/page [:block/uuid page-id]
                                            :block/parent [:block/uuid page-id]
                                            :block/order (str "a" index)
                                            :block/created-at 1 :block/updated-at 1})
                                         block-ids)))
                   self #js {:sql sql :conn conn :schema-ready true}
                   property-id (:block/uuid tags-property)
                   values [(str (:block/uuid task)) "logseq.class/Task" "Task" [(str (:block/uuid task))]]
                   request-for (fn [block-id value]
                                 (semantic-json-request
                                  (str "/semantic/blocks/" block-id "/properties/" property-id
                                       "?graph-id=graph-1")
                                  "PUT" {:value value}))]
               (-> (p/let [response-1 (sync-handler/handle-http self (request-for (nth block-ids 0) (nth values 0)))
                            response-2 (sync-handler/handle-http self (request-for (nth block-ids 1) (nth values 1)))
                            response-3 (sync-handler/handle-http self (request-for (nth block-ids 2) (nth values 2)))
                            response-4 (sync-handler/handle-http self (request-for (nth block-ids 3) (nth values 3)))
                            invalid-response (sync-handler/handle-http
                                              self (request-for (first block-ids) "Missing Class"))
                            invalid-body (json-body invalid-response)]
                     (is (= [200 200 200 200]
                            (mapv #(.-status %) [response-1 response-2 response-3 response-4])))
                     (doseq [block-id block-ids]
                       (is (= #{:logseq.class/Task}
                              (set (map :db/ident (:block/tags (d/entity @conn [:block/uuid block-id])))))))
                     (is (= 400 (.-status invalid-response)))
                     (is (= "property value must resolve to an existing class by UUID, ident, or title"
                            (:error invalid-body))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-batch-set-many-property-can-append-or-reset-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   page-id (random-uuid)
                   block-id (random-uuid)
                   project-id (random-uuid)
                   task (d/entity @conn :logseq.class/Task)
                   tags-property (d/entity @conn :block/tags)
                   _ (d/transact! conn
                                  [{:block/uuid page-id :block/name "page" :block/title "Page"
                                    :block/tags :logseq.class/Page
                                    :block/created-at 1 :block/updated-at 1}
                                   {:db/ident :user.class/Project
                                    :block/uuid project-id :block/name "project" :block/title "Project"
                                    :block/tags :logseq.class/Tag}
                                   {:block/uuid block-id :block/title "Block"
                                    :block/page [:block/uuid page-id]
                                    :block/parent [:block/uuid page-id]
                                    :block/order "a0" :block/tags :user.class/Project
                                    :block/created-at 1 :block/updated-at 1}])
                   self #js {:sql sql :conn conn :schema-ready true}
                   request-for (fn [body]
                                 (semantic-json-request
                                  "/semantic/block-properties/batch-set?graph-id=graph-1"
                                  "POST" body))
                   entry {:block-id (str block-id)
                          :property-id (str (:block/uuid tags-property))
                          :value [(str (:block/uuid task))]}]
               (-> (p/let [append-response (sync-handler/handle-http
                                            self (request-for {:entries [entry]}))
                            _ (is (= 200 (.-status append-response)))
                            _ (is (= #{:user.class/Project :logseq.class/Task}
                                     (set (map :db/ident
                                               (:block/tags (d/entity @conn [:block/uuid block-id]))))))
                            reset-response (sync-handler/handle-http
                                            self (request-for {:entries [entry]
                                                               :isResetExistingValues true}))]
                     (is (= 200 (.-status reset-response)))
                     (is (= #{:logseq.class/Task}
                            (set (map :db/ident
                                      (:block/tags (d/entity @conn [:block/uuid block-id])))))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-status-property-accepts-built-in-aliases-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   page-id (random-uuid)
                   block-ids (repeatedly 3 random-uuid)
                   status-property (d/entity @conn :logseq.property/status)
                   _ (d/transact! conn
                                  (into [{:block/uuid page-id :block/name "page" :block/title "Page"
                                          :block/tags :logseq.class/Page
                                          :block/created-at 1 :block/updated-at 1}]
                                        (map-indexed
                                         (fn [index block-id]
                                           {:block/uuid block-id :block/title (str "Block " index)
                                            :block/page [:block/uuid page-id]
                                            :block/parent [:block/uuid page-id]
                                            :block/order (str "a" index)
                                            :block/created-at 1 :block/updated-at 1})
                                         block-ids)))
                   self #js {:sql sql :conn conn :schema-ready true}
                   property-id (:block/uuid status-property)
                   single-request (semantic-json-request
                                   (str "/semantic/blocks/" (first block-ids) "/properties/"
                                        property-id "?graph-id=graph-1")
                                   "PUT" {:value "TODO"})
                   batch-request (semantic-json-request
                                  "/semantic/block-properties/batch-set?graph-id=graph-1"
                                  "POST" {:entries [{:block-id (str (second block-ids))
                                                     :property-id (str property-id)
                                                     :value "DONE"}]})
                   priority-request (semantic-json-request
                                     (str "/semantic/blocks/" (nth block-ids 2)
                                          "/properties/Priority?graph-id=graph-1")
                                     "PUT" {:value "urgent"})
                   invalid-property-request (semantic-json-request
                                             (str "/semantic/blocks/" (nth block-ids 2)
                                                  "/properties/Missing%20Property?graph-id=graph-1")
                                             "PUT" {:value "urgent"})]
               (-> (p/let [single-response (sync-handler/handle-http self single-request)
                            batch-response (sync-handler/handle-http self batch-request)
                            priority-response (sync-handler/handle-http self priority-request)
                            invalid-property-response (sync-handler/handle-http self invalid-property-request)
                            invalid-property-body (json-body invalid-property-response)]
                     (is (= [200 200 200]
                            (mapv #(.-status %) [single-response batch-response priority-response])))
                     (is (= [:logseq.property/status.todo :logseq.property/status.done]
                            (mapv #(-> (d/entity @conn [:block/uuid %])
                                       :logseq.property/status :db/ident)
                                  (take 2 block-ids))))
                     (is (= :logseq.property/priority.urgent
                            (-> (d/entity @conn [:block/uuid (nth block-ids 2)])
                                :logseq.property/priority :db/ident)))
                     (is (= 400 (.-status invalid-property-response)))
                     (is (= "property not found" (:error invalid-property-body))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-property-routes-accept-ident-and-title-selectors-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   property (outliner-property/upsert-property!
                             conn nil {:logseq.property/type :default
                                       :db/cardinality :db.cardinality/one}
                             {:property-name "API estimate"})
                   property-ident (:db/ident property)
                   self #js {:sql sql :conn conn :schema-ready true}
                   get-request (fn [selector]
                                 (semantic-json-request
                                  (str "/semantic/properties/"
                                       (js/encodeURIComponent selector)
                                       "?graph-id=graph-1") "GET" nil))]
               (-> (p/let [ident-selector (str (namespace property-ident) "/" (name property-ident))
                            ident-response (sync-handler/handle-http self (get-request ident-selector))
                            ident-body (json-body ident-response)
                            title-response (sync-handler/handle-http self (get-request "API estimate"))
                            title-body (json-body title-response)]
                     (is (= 200 (.-status ident-response)))
                     (is (= ident-selector (:ident ident-body)))
                     (is (= 200 (.-status title-response)))
                     (is (= (:uuid ident-body) (:uuid title-body))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-property-routes-reject-invalid-schema-and-built-in-delete-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   status-id (:block/uuid (d/entity @conn :logseq.property/status))
                   self #js {:sql sql :conn conn :schema-ready true}
                   invalid-create (semantic-json-request
                                   "/semantic/properties?graph-id=graph-1" "POST"
                                   {:title "Broken" :type "not-a-property-type"})
                   invalid-update (semantic-json-request
                                   (str "/semantic/properties/" status-id "?graph-id=graph-1") "PATCH"
                                   {:cardinality "not-a-cardinality"})
                   delete-built-in (semantic-json-request
                                    (str "/semantic/properties/" status-id "?graph-id=graph-1") "DELETE" nil)]
               (-> (p/let [create-response (sync-handler/handle-http self invalid-create)
                            update-response (sync-handler/handle-http self invalid-update)
                            delete-response (sync-handler/handle-http self delete-built-in)]
                     (is (= 400 (.-status create-response)))
                     (is (= 400 (.-status update-response)))
                     (is (= 400 (.-status delete-response)))
                     (is (some? (d/entity @conn :logseq.property/status))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-task-routes-create-and-list-db-tasks-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   page-id (random-uuid)
                   todo-id (random-uuid)
                   second-todo-id (random-uuid)
                   done-id (random-uuid)
                   hidden-id (random-uuid)
                   custom-status-id (random-uuid)
                   _ (d/transact! conn [{:block/uuid page-id :block/name "page" :block/title "Page"
                                         :block/tags :logseq.class/Page
                                         :block/created-at 1 :block/updated-at 1}
                                        {:block/uuid todo-id :block/title "Alpha todo"
                                         :block/tags :logseq.class/Task
                                         :logseq.property/status :logseq.property/status.todo
                                         :block/created-at 1 :block/updated-at 1}
                                        {:block/uuid second-todo-id :block/title "Beta todo"
                                         :block/tags :logseq.class/Task
                                         :logseq.property/status :logseq.property/status.todo
                                         :block/created-at 1 :block/updated-at 1}
                                        {:block/uuid done-id :block/title "Completed"
                                         :block/tags :logseq.class/Task
                                         :logseq.property/status :logseq.property/status.done
                                         :block/created-at 1 :block/updated-at 1}
                                        {:block/uuid hidden-id :block/title "Hidden todo"
                                         :block/tags :logseq.class/Task
                                         :logseq.property/status :logseq.property/status.todo
                                         :logseq.property/hide? true
                                         :block/created-at 1 :block/updated-at 1}])
                   _ (outliner-property/upsert-closed-value!
                      conn :logseq.property/status {:id custom-status-id :value "Blocked"})
                   self #js {:sql sql :conn conn :schema-ready true}
                   list-request (semantic-json-request
                                 "/semantic/tasks?graph-id=graph-1&status=todo&limit=1" "GET" nil)
                   create-request (semantic-json-request
                                   "/semantic/tasks?graph-id=graph-1" "POST"
                                   {:title "Ship task API" :page-id (str page-id)
                                    :status (str custom-status-id) :priority "high"})
                   invalid-request (semantic-json-request
                                    "/semantic/tasks?graph-id=graph-1" "POST"
                                    {:title "Invalid task" :page-id (str page-id)
                                     :status "not-a-status"})
                   status-property-id (:block/uuid (d/entity @conn :logseq.property/status))
                   property-request (semantic-json-request
                                     (str "/semantic/properties/" status-property-id "?graph-id=graph-1")
                                     "GET" nil)]
               (-> (p/let [list-response (sync-handler/handle-http self list-request)
                            list-body (json-body list-response)
                            create-response (sync-handler/handle-http self create-request)
                            create-body (json-body create-response)
                            invalid-response (sync-handler/handle-http self invalid-request)
                            invalid-body (json-body invalid-response)
                            property-response (sync-handler/handle-http self property-request)
                            property-body (json-body property-response)]
                     (is (= 200 (.-status list-response)))
                     (is (= ["Alpha todo"] (mapv :title (:tasks list-body))))
                     (is (= ["logseq.property/status.todo"]
                            (mapv #(get-in % [:status :ident]) (:tasks list-body))))
                     (is (string? (:next-cursor list-body)))
                     (is (= 201 (.-status create-response)))
                     (is (= "Ship task API" (:title create-body)))
                     (is (= (str custom-status-id) (get-in create-body [:status :uuid])))
                     (is (= "logseq.property/priority.high" (get-in create-body [:priority :ident])))
                     (let [created (d/entity @conn [:block/uuid (uuid (:uuid create-body))])]
                       (is (= #{:logseq.class/Task} (set (map :db/ident (:block/tags created)))))
                       (is (= custom-status-id
                              (:block/uuid (:logseq.property/status created))))
                       (is (= :logseq.property/priority.high
                              (:db/ident (:logseq.property/priority created)))))
                     (is (= 400 (.-status invalid-response)))
                     (is (= "invalid task status" (:error invalid-body)))
                     (is (= 200 (.-status property-response)))
                     (is (contains? (set (map :uuid (:choices property-body)))
                                    (str custom-status-id))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-inline-title-replaces-the-offloaded-title-in-the-journal-test
  (async done
    (with-memory-sql-async
      (fn [sql]
        (let [conn (storage/open-conn sql)
              self #js {:sql sql :conn conn :schema-ready true}
              page-uuid (random-uuid)
              block-uuid (random-uuid)
              entity [:block/uuid block-uuid]
              attr :logseq.property.sync/large-title-object
              title (apply str (repeat 4101 "a"))
              object {:asset-type "txt" :asset-uuid (str (random-uuid))
                      :title-checksum "94521b08dcca334a"}
              _ (d/transact! conn (create-graph/build-db-initial-data "{}"))
              _ (d/transact! conn [{:block/uuid page-uuid :block/name "title page" :block/title "Title page"
                                    :block/tags :logseq.class/Page :block/created-at 1 :block/updated-at 1}
                                   {:block/uuid block-uuid :block/title ""
                                    :block/page [:block/uuid page-uuid] :block/parent [:block/uuid page-uuid]
                                    :block/order "a0" :block/created-at 1 :block/updated-at 1
                                    attr object}])
              before (storage/get-t sql)
              before-db @conn
              request (semantic-json-request (str "/semantic/blocks/" block-uuid "?graph-id=graph-1")
                                             "PATCH" {:title title})]
          (-> (p/let [response (sync-handler/handle-http self request)]
                (is (= 200 (.-status response)))
                (is (= title (:block/title (d/entity @conn entity))))
                (is (nil? (get (d/entity @conn entity) attr)))
                (let [rows (storage/fetch-tx-since sql before)
                      replica (reduce (fn [db row] (:db-after (d/with db (protocol/transit->tx (:tx row)))))
                                      before-db rows)]
                  (is (= [(inc before)] (mapv :t rows)))
                  (is (nil? (get (d/entity replica entity) attr)))
                  (is (= (storage/get-checksum sql) (sync-checksum/recompute-checksum replica)))))
              (p/then (fn [] (done)))
              (p/catch (fn [error] (is false (str error)) (done)))))))))

(deftest semantic-writes-retain-the-authenticated-creator-test
  (async done
    (with-memory-sql-async
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (sqlite-export/create-conn)
              self #js {:sql sql :conn conn :schema-ready true}
              alice (random-uuid)
              bob (random-uuid)
              reports (atom [])
              call (fn [actor path method body]
                     (let [request (semantic-json-request path method body)]
                       (.set (.-headers request) "x-logseq-sync-actor"
                             (js/encodeURIComponent (js/JSON.stringify #js {"sub" (str actor)
                                                                           "cognito:username" "Creator"
                                                                           "email" "creator@example.com"})))
                       (p/let [response (sync-handler/handle-http self request)]
                         (is (.-ok response))
                         (json-body response))))
              author (fn [id]
                       (some-> (d/entity @conn [:block/uuid (uuid id)])
                               :logseq.property/created-by-ref :block/uuid))]
          (d/listen! conn ::creator-reports #(swap! reports conj %))
          (-> (p/let [page (call alice "/semantic/pages?graph-id=graph-1" "POST" {:title "Authored page"})
                      inserted (call alice (str "/semantic/blocks/" (:uuid page) "/children?graph-id=graph-1") "POST"
                                     {:position "append" :blocks [{:title "First [[New reference]]"} {:title "Second"}]})
                      block-id (get-in inserted [:blocks 0 :uuid])
                      blank-id (get-in inserted [:blocks 1 :uuid])
                      _cleared (d/transact! conn [[:db/add [:block/uuid (uuid blank-id)] :block/title ""]])
                      before-task (count @reports)
                      task (call bob "/semantic/tasks?graph-id=graph-1" "POST" {:title "Authored task"})
                      task-transactions (- (count @reports) before-task)
                      edited (call bob (str "/semantic/blocks/" block-id "?graph-id=graph-1") "PATCH" {:title "Edited"})
                      filled (call bob (str "/semantic/blocks/" blank-id "?graph-id=graph-1") "PATCH" {:title "First text"})]
                (is (= "Edited" (:title edited)))
                (is (= "First text" (:title filled)))
                (is (= alice (author (:uuid page))))
                (is (= alice (author block-id)))
                (is (= bob (author blank-id)))
                (is (= bob (author (:uuid task))))
                (is (= alice (:block/uuid (:logseq.property/created-by-ref
                                          (d/entity @conn (:e (first (d/datoms @conn :avet :block/name "new reference"))))))))
                (is (= 1 task-transactions))
                (is (= 2 (count (d/datoms @conn :avet :logseq.property.user/email "creator@example.com")))))
              (p/then (fn [] (d/unlisten! conn ::creator-reports) (done)))
              (p/catch (fn [error]
                         (d/unlisten! conn ::creator-reports)
                         (is false (str error))
                         (done)))))))))

(deftest semantic-write-canonicalizes-non-uuid-actor-sub-test
  (async done
    (with-memory-sql-async
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (sqlite-export/create-conn)
              self #js {:sql sql :conn conn :schema-ready true}
              sub "cli-sync-stress-user"
              canonical-user-uuid (transit/uuid sub)
              request (semantic-json-request "/semantic/pages?graph-id=graph-1" "POST"
                                             {:title "Canonical actor page"})]
          (.set (.-headers request) "x-logseq-sync-actor"
                (js/encodeURIComponent
                 (js/JSON.stringify #js {"sub" sub
                                        "cognito:username" "Creator"
                                        "email" "creator@example.com"})))
          (-> (p/let [response (sync-handler/handle-http self request)]
                (is (.-ok response))
                (let [user (d/entity @conn [:block/uuid canonical-user-uuid])]
                  (is (some? user))
                  (is (= (str canonical-user-uuid) (str (:block/uuid user))))
                  (is (= 1 (count (d/datoms @conn :avet :logseq.property.user/email
                                             "creator@example.com"))))))
              (p/then (fn [] (done)))
              (p/catch (fn [error] (is false (str error)) (done)))))))))

(deftest semantic-create-task-uses-one-transaction-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   tx-reports (atom [])
                   self #js {:sql sql :conn conn :schema-ready true}
                   request (semantic-json-request
                            "/semantic/tasks?graph-id=graph-1" "POST"
                            {:title "Atomic task" :status "TODO" :priority "HIGH"
                             :scheduled 1783900800000 :deadline 1783987200000})]
               (d/listen! conn ::semantic-create-task-tx
                          #(swap! tx-reports conj %))
               (-> (p/let [response (sync-handler/handle-http self request)
                            body (json-body response)]
                     (d/unlisten! conn ::semantic-create-task-tx)
                     (is (= 201 (.-status response)))
                     (is (= 1 (count @tx-reports)))
                     (is (= 1 (count (d/datoms @conn :avet :block/journal-day))))
                     (is (= "logseq.property/status.todo" (get-in body [:status :ident])))
                     (is (= "logseq.property/priority.high" (get-in body [:priority :ident])))
                     (is (= 1783900800000 (:scheduled body)))
                     (is (= 1783987200000 (:deadline body))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (d/unlisten! conn ::semantic-create-task-tx)
                              (is false (str error))
                              (done)))))))))

(deftest semantic-invalid-task-does-not-create-today-journal-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   self #js {:sql sql :conn conn :schema-ready true}
                   request (semantic-json-request
                            "/semantic/tasks?graph-id=graph-1" "POST"
                            {:title "Invalid task" :status "not-a-status"})]
               (-> (p/let [response (sync-handler/handle-http self request)
                            body (json-body response)]
                     (is (= 400 (.-status response)))
                     (is (= "invalid task status" (:error body)))
                     (is (empty? (d/datoms @conn :avet :block/journal-day))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-asset-get-returns-valid-temporary-link-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (storage/open-conn sql)
                   asset-id (random-uuid)
                   env #js {"ASSET_LINK_SECRET" "test-asset-link-secret"}
                   _ (d/transact! conn [{:block/uuid asset-id
                                         :block/title "diagram.png"
                                         :logseq.property.asset/type "png"
                                         :logseq.property.asset/size 42}])
                   self #js {:sql sql :conn conn :schema-ready true :env env}
                   request (semantic-json-request
                            (str "/semantic/assets/" asset-id "?graph-id=graph-1") "GET" nil)]
               (-> (p/let [response (sync-handler/handle-http self request)
                            body (json-body response)
                            link-request (js/Request. (:url body))
                            valid? (asset-link/<valid-request? link-request env)]
                     (is (= 200 (.-status response)))
                     (is (= (str asset-id) (:uuid body)))
                     (is (true? valid?)))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-asset-list-and-upload-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   page-id (random-uuid)
                   old-asset-id (random-uuid)
                   puts (atom [])
                   deletes (atom [])
                   bucket #js {:put (fn [key payload options]
                                      (swap! puts conj [key payload options])
                                      (p/resolved #js {}))
                              :delete (fn [key]
                                        (swap! deletes conj key)
                                        (p/resolved nil))}
                   env #js {"LOGSEQ_SYNC_ASSETS" bucket}
                   _ (d/transact! conn [{:block/uuid page-id :block/name "page" :block/title "Page"
                                         :block/tags :logseq.class/Page
                                         :block/created-at 1 :block/updated-at 1}
                                        {:block/uuid old-asset-id :block/title "Old asset"
                                         :logseq.property.asset/type "png"
                                         :logseq.property.asset/size 1
                                         :logseq.property.asset/checksum "old"
                                         :block/tags :logseq.class/Asset
                                         :block/created-at 1000 :block/updated-at 1000}])
                   self #js {:sql sql :conn conn :schema-ready true :env env}
                   checksum (apply str (repeat 64 "a"))
                   upload-request (fn [filename title size file-checksum]
                                    (js/Request.
                                     (str "http://localhost/semantic/assets?graph-id=graph-1"
                                          "&file-name=" (js/encodeURIComponent filename)
                                          "&title=" (js/encodeURIComponent title)
                                          "&page-id=" page-id
                                          "&size=" size
                                          "&checksum=" file-checksum)
                                     #js {:method "POST"
                                          :headers #js {"content-type" "application/octet-stream"}
                                          :body (js/Blob. #js [(js/Uint8Array. #js [1 2 3 4])])}))]
               (-> (p/let [create-response (sync-handler/handle-http
                                            self (upload-request "photo.png" "Photo" 4 checksum))
                            create-body (json-body create-response)
                            list-response (sync-handler/handle-http
                                           self (semantic-json-request
                                                 "/semantic/assets?graph-id=graph-1&created-after=2000"
                                                 "GET" nil))
                            list-body (json-body list-response)
                            duplicate-response (sync-handler/handle-http
                                                self (upload-request "copy.png" "Copy" 4 checksum))
                            failed-response (p/with-redefs
                                              [outliner-core/insert-blocks!
                                               (fn [& _] (throw (js/Error. "insert failed")))]
                                              (sync-handler/handle-http
                                               self (upload-request "broken.pdf" "Broken" 4
                                                                    (apply str (repeat 64 "b")))))
                            oversized-response (sync-handler/handle-http
                                                self (upload-request "huge.zip" "Huge" 209715201
                                                                     (apply str (repeat 64 "c"))))]
                     (is (= 201 (.-status create-response)))
                     (is (= "Photo" (:title create-body)))
                     (is (= "png" (:type create-body)))
                     (is (= 4 (:size create-body)))
                     (is (= 64 (count (:checksum create-body))))
                     (is (= 2 (count @puts)))
                     (when-let [[key payload options] (first @puts)]
                       (is (= (str "graph-1/" (:uuid create-body) ".png") key))
                       (is (fn? (.-getReader payload)))
                       (is (= "application/octet-stream" (aget (aget options "httpMetadata") "contentType")))
                       (is (= (:checksum create-body) (aget (aget options "customMetadata") "checksum"))))
                     (when (string? (:uuid create-body))
                       (let [asset (d/entity @conn [:block/uuid (uuid (:uuid create-body))])]
                         (is (= page-id (:block/uuid (:block/page asset))))
                         (is (= #{:logseq.class/Asset} (set (map :db/ident (:block/tags asset)))))
                         (is (= {:checksum checksum :type "png"}
                                (:logseq.property.asset/remote-metadata asset)))))
                     (is (= 200 (.-status list-response)))
                     (is (= [(:uuid create-body)] (mapv :uuid (:assets list-body))))
                     (is (= 409 (.-status duplicate-response)))
                     (is (= 500 (.-status failed-response)))
                     (is (= 1 (count @deletes)))
                     (is (some-> (first @deletes) (string/ends-with? ".pdf") true?))
                     (is (= 413 (.-status oversized-response)))
                     (is (= 2 (count @puts))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(deftest semantic-base64-asset-upload-decodes-before-r2-test
  (async done
         (with-memory-sql-async
           (fn [sql]
             (storage/init-schema! sql)
             (let [conn (sqlite-export/create-conn)
                   page-id (random-uuid)
                   uploaded (atom [])
                   bucket #js {:put (fn [_key payload _options]
                                      (p/let [buffer (.arrayBuffer (js/Response. payload))]
                                        (swap! uploaded conj (js/Uint8Array. buffer))
                                        #js {}))
                              :delete (fn [_] (p/resolved nil))}
                   _ (d/transact! conn [{:block/uuid page-id :block/name "page" :block/title "Page"
                                         :block/tags :logseq.class/Page}])
                   self #js {:sql sql :conn conn :schema-ready true
                             :env #js {"LOGSEQ_SYNC_ASSETS" bucket}}
                   request (fn [body checksum]
                             (js/Request.
                              (str "http://localhost/semantic/assets?graph-id=graph-1"
                                   "&file-name=image.png&page-id=" page-id
                                   "&size=4&checksum=" checksum "&encoding=base64")
                              #js {:method "POST"
                                   :headers #js {"content-type" "text/plain"}
                                   :body body}))]
               (-> (p/let [response (sync-handler/handle-http
                                     self (request "AQIDBA==" (apply str (repeat 64 "d"))))
                            invalid-response (sync-handler/handle-http
                                              self (request "not base64!" (apply str (repeat 64 "e"))))]
                     (is (= 201 (.-status response)))
                     (let [^js payload (first @uploaded)]
                       (is (= 4 (.-byteLength payload)))
                       (is (= 1 (aget payload 0)))
                       (is (= 2 (aget payload 1)))
                       (is (= 3 (aget payload 2)))
                       (is (= 4 (aget payload 3))))
                     (is (= 400 (.-status invalid-response)))
                     (is (= 1 (count @uploaded))))
                   (p/then (fn [] (done)))
                   (p/catch (fn [error]
                              (is false (str error))
                              (done)))))))))

(defn- seeded-rng
  [seed0]
  (let [state (atom (bit-or (long seed0) 0))]
    (fn []
      (let [s (swap! state
                     (fn [x]
                       (let [x (bit-xor x (bit-shift-left x 13))
                             x (bit-xor x (bit-shift-right x 17))
                             x (bit-xor x (bit-shift-left x 5))]
                         (bit-or x 0))))]
        (/ (double (unsigned-bit-shift-right s 0)) 4294967296.0)))))

(defn- rand-int*
  [rng n]
  (js/Math.floor (* (rng) n)))

(defn- pick-rand
  [rng coll]
  (when (seq coll)
    (nth coll (rand-int* rng (count coll)))))

(defn- block-uuids-by-predicate
  [db pred]
  (->> (d/datoms db :avet :block/uuid)
       (map :e)
       distinct
       (keep (fn [eid]
               (let [ent (d/entity db eid)
                     uuid (:block/uuid ent)]
                 (when (and uuid (pred ent))
                   (str uuid)))))
       vec))

(defn- page-uuids
  [db]
  (block-uuids-by-predicate db #(some? (:block/name %))))

(defn- non-page-block-uuids
  [db]
  (block-uuids-by-predicate db #(nil? (:block/name %))))

(defn- all-block-uuids
  [db]
  (block-uuids-by-predicate db (constantly true)))

(defn- gen-server-tx-entry
  [rng db step]
  (let [page-ids (page-uuids db)
        block-ids (non-page-block-uuids db)
        all-ids (all-block-uuids db)
        op (rand-int* rng 6)]
    (case op
      ;; Explicit empty rebase no-op
      0 {:tx (protocol/tx->transit [])
         :outliner-op :rebase}

      ;; stale retract in :fix should be sanitized away (often no-op)
      1 {:tx (protocol/tx->transit [[:db/retractEntity [:block/uuid (random-uuid)]]])
         :outliner-op :fix}

      ;; update title
      2 (if-let [target-id (pick-rand rng all-ids)]
          {:tx (protocol/tx->transit [[:db/add [:block/uuid (uuid target-id)]
                                       :block/title
                                       (str "server-fuzz-title-" step)]])
           :outliner-op :save-block}
          {:tx (protocol/tx->transit [])
           :outliner-op :rebase})

      ;; move block parent/page
      3 (if (and (seq block-ids) (seq page-ids))
          (let [child (pick-rand rng block-ids)
                parent (or (pick-rand rng block-ids)
                           child)
                page (pick-rand rng page-ids)]
            {:tx (protocol/tx->transit [[:db/add [:block/uuid (uuid child)]
                                         :block/parent
                                         [:block/uuid (uuid parent)]]
                                       [:db/add [:block/uuid (uuid child)]
                                        :block/page
                                        [:block/uuid (uuid page)]]])
             :outliner-op :move-blocks})
          {:tx (protocol/tx->transit [])
           :outliner-op :rebase})

      ;; add block
      4 (if (seq page-ids)
          (let [page (pick-rand rng page-ids)
                parent (or (pick-rand rng block-ids)
                           page)
                new-uuid (random-uuid)]
            {:tx (protocol/tx->transit [{:db/id -1
                                         :block/uuid new-uuid
                                         :block/title (str "server-fuzz-add-" step)
                                         :block/order (str "a" (rand-int* rng 9))
                                         :block/parent [:block/uuid (uuid parent)]
                                         :block/page [:block/uuid (uuid page)]}])
             :outliner-op :insert-blocks})
          {:tx (protocol/tx->transit [])
           :outliner-op :rebase})

      ;; delete non-page block
      (if-let [victim (pick-rand rng block-ids)]
        {:tx (protocol/tx->transit [[:db/retractEntity [:block/uuid (uuid victim)]]])
         :outliner-op :delete-blocks}
        {:tx (protocol/tx->transit [])
         :outliner-op :rebase}))))

(defn- empty-sql []
  #js {:exec (fn [& _] #js [])})

(defn- make-server-self
  []
  (let [sql (test-sql/make-sql)
        conn (storage/open-conn sql)
        self #js {:sql sql
                  :conn conn
                  :schema-ready true}]
    {:sql sql
     :conn conn
     :self self}))

(defn- apply-entries!
  [^js self entries]
  (loop [t-before (storage/get-t (.-sql self))
         remaining entries]
    (if-let [entry (first remaining)]
      (let [response (with-redefs [ws/broadcast! (fn [& _] nil)]
                       (sync-handler/handle-tx-batch! self nil [entry] t-before))]
        (is (= "tx/batch/ok" (:type response)))
        (is (number? (:t-before response)))
        (when (number? (:t-before response))
          (is (= (:txs response)
                 (storage/fetch-tx-since (.-sql self) (:t-before response)))))
        (recur (:t response) (next remaining)))
      t-before)))

(defn- apply-batch-with-t!
  [^js self t-before entries]
  (with-redefs [ws/broadcast! (fn [& _] nil)]
    (sync-handler/handle-tx-batch! self nil entries t-before)))

(deftest journal-replays-built-in-refs-on-a-replica-with-different-eids-test
  (doseq [encrypted? [false true]]
    (testing (str "encrypted? " encrypted?)
      (with-memory-sql
        (fn [sql]
          (let [conn (storage/open-conn sql)
                self #js {:sql sql :conn conn :schema-ready true}
                replica (d/create-conn db-schema/schema)
                page (random-uuid)
                block (random-uuid)
                mode {:db/ident :logseq.kv/graph-rtc-e2ee? :kv/value encrypted?}
                entry {:tx-id (random-uuid) :outliner-op :insert-blocks
                       :tx (protocol/tx->transit
                            [{:db/id -1 :block/uuid page :block/name "sync-page" :block/title "Page"}
                             {:block/uuid block :block/title "Block" :block/order "a0"
                              :block/page -1 :block/parent -1 :block/created-at 1}])}]
            (d/transact! conn [mode] {:db-sync/skip-tx-log? true})
            (d/transact! replica [mode {:db/ident :local-only/eid}])
            (is (nil? (d/entity @conn :block/parent)))
            (is (= "tx/batch/ok" (:type (apply-batch-with-t! self 0 [entry]))))
            (let [rows (storage/fetch-tx-since sql 0)
                  get-page-id (fn [db] (:db/id (d/entity db [:block/uuid page])))]
              (is (= [1] (mapv :t rows)))
              (d/transact! replica (protocol/transit->tx (:tx (first rows))))
              (is (not= (get-page-id @conn) (get-page-id @replica)))
              (let [replayed (d/entity @replica [:block/uuid block])]
                (is (= page (get-in replayed [:block/parent :block/uuid])))
                (is (= page (get-in replayed [:block/page :block/uuid])))
                (is (= 1 (:block/created-at replayed))))
              (is (= (storage/get-checksum sql)
                     (sync-checksum/recompute-checksum @replica))))))))))

(defn- assert-server-checksum-step!
  [sql conn prev-t prev-checksum response label]
  (let [stored-checksum (storage/get-checksum sql)
        recomputed-checksum (sync-checksum/recompute-checksum @conn)
        new-t (storage/get-t sql)
        accepted? (= "tx/batch/ok" (:type response))
        advanced? (> new-t prev-t)]
    (is (= new-t (:t response))
        (str label " response.t should match storage t"))
    (if accepted?
      (if advanced?
        (do
          (is (string? stored-checksum)
              (str label " stored checksum missing after mutation"))
          (is (= recomputed-checksum stored-checksum)
              (str label " stored checksum should equal full recompute")))
        (is (= prev-checksum stored-checksum)
            (str label " checksum changed on no-op accepted batch")))
      (do
        (is (= "tx/reject" (:type response))
            (str label " expected tx rejection"))
        (is (= prev-t new-t)
            (str label " rejected tx should not change t"))
        (is (= prev-checksum stored-checksum)
            (str label " rejected tx should not change checksum"))))
    {:accepted? accepted?
     :advanced? advanced?
     :t new-t
     :checksum stored-checksum}))

(defn- block-placement
  [db block-uuid]
  (let [ent (d/pull db [{:block/parent [:block/uuid :block/name]}
                        {:block/page [:block/uuid :block/name]}
                        :block/order]
                    [:block/uuid block-uuid])]
    {:parent-uuid (get-in ent [:block/parent :block/uuid])
     :parent-page? (boolean (get-in ent [:block/parent :block/name]))
     :page-uuid (get-in ent [:block/page :block/uuid])
     :order (:block/order ent)}))

(defn- no-op-rebase-entry
  []
  {:tx (protocol/tx->transit [])
   :outliner-op :rebase})

(defn- tx-entry-applicable?
  [db {:keys [tx]}]
  (try
    (d/with db (protocol/transit->tx tx))
    true
    (catch :default _
      false)))

(defn- tx-entries-applicable?
  [db entries]
  (every? (partial tx-entry-applicable? db) entries))

(defn- make-insert-command
  [rng db step]
  (let [pages (page-uuids db)
        blocks (non-page-block-uuids db)]
    (if-let [page-id (pick-rand rng pages)]
      (let [parent-id (or (pick-rand rng blocks) page-id)
            new-uuid (random-uuid)
            entry {:tx (protocol/tx->transit [{:db/id -1
                                               :block/uuid new-uuid
                                               :block/title (str "rand-insert-" step)
                                               :block/order (str "a" step "-" (rand-int* rng 9))
                                               :block/parent [:block/uuid (uuid parent-id)]
                                               :block/page [:block/uuid (uuid page-id)]}])
                   :outliner-op :insert-blocks}
            inverse {:tx (protocol/tx->transit [[:db/retractEntity [:block/uuid new-uuid]]])
                     :outliner-op :delete-blocks}]
        {:forward [entry]
         :inverse [inverse]
         :undoable? true})
      {:forward [(no-op-rebase-entry)]
       :undoable? false})))

(defn- make-title-command
  [rng db step]
  (if-let [target-id (pick-rand rng (all-block-uuids db))]
    (let [target-uuid (uuid target-id)
          old-title (or (:block/title (d/pull db [:block/title] [:block/uuid target-uuid])) "")
          new-title (str "rand-title-" step)]
      {:forward [{:tx (protocol/tx->transit [[:db/add [:block/uuid target-uuid]
                                              :block/title
                                              new-title]])
                  :outliner-op :save-block}]
       :inverse [{:tx (protocol/tx->transit [[:db/add [:block/uuid target-uuid]
                                              :block/title
                                              old-title]])
                  :outliner-op :save-block}]
       :undoable? true})
    {:forward [(no-op-rebase-entry)]
     :undoable? false}))

(defn- make-move-like-command
  [db target-id new-parent-id new-page-id new-order outliner-op]
  (let [target-uuid (uuid target-id)
        placement (block-placement db target-uuid)]
    (if (and (:parent-uuid placement) (:page-uuid placement))
      {:forward [{:tx (protocol/tx->transit [[:db/add [:block/uuid target-uuid]
                                              :block/parent
                                              [:block/uuid (uuid new-parent-id)]]
                                            [:db/add [:block/uuid target-uuid]
                                             :block/page
                                             [:block/uuid (uuid new-page-id)]]
                                            [:db/add [:block/uuid target-uuid]
                                             :block/order
                                             new-order]])
                  :outliner-op outliner-op}]
       :inverse [{:tx (protocol/tx->transit [[:db/add [:block/uuid target-uuid]
                                              :block/parent
                                              [:block/uuid (:parent-uuid placement)]]
                                            [:db/add [:block/uuid target-uuid]
                                             :block/page
                                             [:block/uuid (:page-uuid placement)]]
                                            [:db/add [:block/uuid target-uuid]
                                             :block/order
                                             (:order placement)]])
                  :outliner-op outliner-op}]
       :undoable? true}
      {:forward [(no-op-rebase-entry)]
       :undoable? false})))

(defn- make-random-move-command
  [rng db step]
  (let [blocks (non-page-block-uuids db)
        pages (page-uuids db)]
    (if (and (seq blocks) (seq pages))
      (let [target-id (pick-rand rng blocks)
            parent-candidates (vec (remove #{target-id} (concat blocks pages)))
            parent-id (or (pick-rand rng parent-candidates) (pick-rand rng pages))
            page-id (pick-rand rng pages)]
        (make-move-like-command db target-id parent-id page-id (str "m" step) :move-blocks))
      {:forward [(no-op-rebase-entry)]
       :undoable? false})))

(defn- make-random-indent-command
  [rng db step]
  (let [blocks (non-page-block-uuids db)
        pages (page-uuids db)]
    (if (and (seq blocks) (seq pages))
      (let [child-id (pick-rand rng blocks)
            parent-candidates (vec (remove #{child-id} blocks))
            parent-id (or (pick-rand rng parent-candidates)
                          (pick-rand rng pages))
            page-id (pick-rand rng pages)]
        (make-move-like-command db child-id parent-id page-id (str "i" step) :indent-blocks))
      {:forward [(no-op-rebase-entry)]
       :undoable? false})))

(defn- make-random-outdent-command
  [rng db step]
  (let [candidates (->> (non-page-block-uuids db)
                        (keep (fn [block-id]
                                (let [placement (block-placement db (uuid block-id))]
                                  (when (and (:parent-uuid placement)
                                             (not (:parent-page? placement))
                                             (:page-uuid placement))
                                    block-id))))
                        vec)]
    (if-let [child-id (pick-rand rng candidates)]
      (let [child-uuid (uuid child-id)
            placement (block-placement db child-uuid)
            parent-placement (block-placement db (:parent-uuid placement))]
        (if-let [grandparent-uuid (:parent-uuid parent-placement)]
          (make-move-like-command db child-id (str grandparent-uuid) (str (:page-uuid placement)) (str "o" step "-" (rand-int* rng 9)) :outdent-blocks)
          {:forward [(no-op-rebase-entry)]
           :undoable? false}))
      {:forward [(no-op-rebase-entry)]
       :undoable? false})))

(defn- make-random-delete-entry
  [rng db]
  (if-let [victim-id (pick-rand rng (non-page-block-uuids db))]
    {:tx (protocol/tx->transit [[:db/retractEntity [:block/uuid (uuid victim-id)]]])
     :outliner-op :delete-blocks}
    (no-op-rebase-entry)))

(defn- make-stale-add-after-delete-conflict
  [rng db step]
  (let [blocks (non-page-block-uuids db)
        pages (page-uuids db)]
    (when (and (seq blocks) (seq pages))
      (let [victim-id (pick-rand rng blocks)
            page-id (pick-rand rng pages)
            stale-child-uuid (random-uuid)]
        {:delete-entry {:tx (protocol/tx->transit [[:db/retractEntity [:block/uuid (uuid victim-id)]]])
                        :outliner-op :delete-blocks}
         :stale-add-entry {:tx (protocol/tx->transit [{:db/id -1
                                                       :block/uuid stale-child-uuid
                                                       :block/title (str "stale-child-" step)
                                                       :block/order (str "c" step)
                                                       :block/parent [:block/uuid (uuid victim-id)]
                                                       :block/page [:block/uuid (uuid page-id)]}])
                           :outliner-op :insert-blocks}}))))

(defn- request-url
  ([]
   (request-url "/sync/graph-1/snapshot/download?graph-id=graph-1"))
  ([path]
   (let [request (js/Request. (str "http://localhost" path)
                              #js {:method "GET"})]
     {:request request
      :url (js/URL. (.-url request))})))

(defn- passthrough-compression-stream-constructor []
  (js* "function(_format){ return new TransformStream(); }"))

(deftest index-collection-bounds-deletes-and-forgets-work-on-snapshot-replacement
  (with-memory-sql
    (fn [sql]
      (storage/init-schema! sql)
      (let [self #js {:sql sql :conn (d/create-conn db-schema/schema) :schema-ready true}
            root! (fn [addr]
                    (common/sql-exec sql "insert or replace into kvs(addr, content) values (0, ?)"
                                     (common/write-transit {:eavt addr :aevt 3 :avet 4})))
            addresses #(mapv (fn [row] (aget row "addr"))
                             (common/get-sql-rows (common/sql-exec sql "select addr from kvs order by addr")))
            collect! #(#'sync-handler/maybe-collect-index-rows! self 256)]
        (root! 2)
        (common/sql-exec sql
                         (str "insert into kvs(addr, addresses) values (1,null),(2,'[5]'),(3,null),(4,null),"
                              "(5,null),(6,null),(7,null),(8,null),(9,null),(10,null)"))
        (with-redefs [sync-handler/kvs-delete-batch-size 2]
          (collect!)
          (is (= [0 1 2 3 4 5 8 9 10] (addresses)))
          (set! (.-graph-readers self) 1)
          (collect!)
          (is (= [0 1 2 3 4 5 8 9 10] (addresses)))
          (set! (.-graph-readers self) 0)
          (collect!)
          (is (= [0 1 2 3 4 5 10] (addresses)))
          (testing "an address queued before a replacement can be live in its new root"
            (root! 10)
            (set! (.-conn self) (d/create-conn db-schema/schema))
            (collect!)
            (collect!)
            (is (= [0 1 3 4 10] (addresses)))))))))

(deftest snapshot-download-returns-the-current-journal-position-test
  (async done
    (with-memory-sql-async
      (fn [sql]
        (let [conn (storage/open-conn sql)
              self #js {:sql sql :conn conn :schema-ready true
                        :env #js {"DB_SYNC_SNAPSHOT_STREAM_GZIP" "false"}}
              block-id (random-uuid)
              apply! (fn [t title]
                       (apply-batch-with-t!
                        self t [{:tx-id (random-uuid) :outliner-op :save-block
                                 :tx (protocol/tx->transit [{:block/uuid block-id :block/title title
                                                              :block/name "snapshot-parity"}])}]))
              accepted (apply! 0 "Before download")
              {:keys [request]} (request-url)]
          (p/with-redefs [sync-handler/snapshot-download-batch-size 1
                          sync-handler/kvs-collection-interval 1]
            (-> (p/let [response (sync-handler/handle-http self request)
                        body (json-body response)
                        at-stream-start (apply! 1 "Snapshot content")
                        snapshot-response (sync-handler/handle-http self (js/Request. (:url body)))
                        headers (.-headers snapshot-response)
                        snapshot-t (js/Number (.get headers "x-snapshot-t"))
                        newer (apply! 2 "After stream started")
                        payload (.arrayBuffer snapshot-response)
                        rows (snapshot/finalize-framed-buffer (js/Uint8Array. payload))
                        tail (:txs (sync-handler/pull-response self snapshot-t))
                        followup (sync-handler/handle-http self (js/Request. (:url body)))
                        _ (.arrayBuffer followup)
                        count-after-readers (-> (common/sql-exec sql "select count(*) as n from kvs")
                                                common/get-sql-rows first .-n)]
                  (is (= 200 (.-status response) (.-status snapshot-response)))
                  (is (= 1 (:t accepted) (:t body)))
                  (is (= "stream/graph-1.snapshot" (:key body)))
                  (is (= 2 (:t at-stream-start) snapshot-t))
                  (is (= (:checksum at-stream-start) (.get headers "x-snapshot-checksum")))
                  (is (= (:checksum newer)
                         (.get (.-headers followup) "x-snapshot-checksum")))
                  (is (= 3 (:t newer)))
                  (is (= (count rows) (js/Number (.get headers "x-snapshot-row-count"))))
                  (is (= 1 (count tail)))
                  (is (= "After stream started" (:block/title (d/entity @conn [:block/uuid block-id]))))
                  (is (= count-after-readers
                         (js/Number (.get (.-headers followup) "x-snapshot-row-count"))))
                  (with-memory-sql
                    (fn [downloaded-sql]
                      (storage/init-schema! downloaded-sql)
                      (#'sync-handler/import-snapshot-rows! downloaded-sql "kvs" rows)
                      (let [restored (storage/open-conn downloaded-sql)
                            title (fn [] (:block/title (d/entity @restored [:block/uuid block-id])))]
                        (is (= "Snapshot content" (title)))
                        (is (= (:checksum at-stream-start) (sync-checksum/recompute-checksum @restored)))
                        (doseq [{:keys [tx]} tail]
                          (d/transact! restored (protocol/transit->tx tx)))
                        (is (= "After stream started" (title)))
                        (is (= (:checksum newer) (storage/get-checksum downloaded-sql)
                               (sync-checksum/recompute-checksum @restored)))))))
                (p/catch (fn [error] (is false (str error))))
                (p/finally done))))))))

(deftest snapshot-receipts-are-bounded-by-the-pinned-position-test
  (async done
    (with-memory-sql-async
      (fn [sql]
        (let [covered (random-uuid)
              later (random-uuid)
              unsent (random-uuid)
              self #js {:sql sql :schema-ready true}
              fetch-receipts (fn [through ids]
                               (let [query (str "/sync/graph-1/tx/receipts?through=" through
                                                (apply str (map #(str "&tx-id=" %) ids)))
                                     {:keys [request]} (request-url query)]
                                 (sync-handler/handle-http self request)))]
          (storage/init-schema! sql)
          (doseq [[t id] [[1 covered] [2 covered] [3 covered] [4 later]]]
            (storage/append-tx! sql t "payload must not be decoded" 0 nil id))
          (storage/set-t! sql 4)
          (-> (p/let [response (fetch-receipts 2 [covered later unsent covered])
                      body (json-body response)
                      empty-response (fetch-receipts 0 [covered])
                      empty-body (json-body empty-response)
                      future (fetch-receipts 5 [covered])
                      invalid (fetch-receipts "2x" [covered])
                      invalid-id (fetch-receipts 2 ["bad-id"])
                      too-many (fetch-receipts 2 (repeat 65 covered))]
                (is (= 200 (.-status response)))
                (is (= {:through 2 :receipts [{:tx-id (str covered) :t 2}]} body))
                (is (= {:through 0 :receipts []} empty-body))
                (is (= 409 (.-status future)))
                (is (= 400 (.-status invalid) (.-status invalid-id) (.-status too-many)))
                (is (= 4 (storage/get-t sql))))
              (p/catch (fn [error] (is false (str error))))
              (p/finally done)))))))

(deftest first-stream-anchors-a-legacy-published-snapshot-test
  (async done
    (with-memory-sql-async
      (fn [sql]
        (let [conn (storage/open-conn sql)
              _ (d/transact! conn [{:block/uuid (random-uuid)
                                    :block/name "legacy" :block/title "Legacy"}]
                             {:db-sync/skip-tx-log? true})
              _ (storage/set-meta! sql :snapshot-uploading? false)
              checksum (sync-checksum/recompute-checksum @conn)
              self #js {:sql sql :schema-ready true
                        :env #js {"DB_SYNC_SNAPSHOT_STREAM_GZIP" "false"}}
              {:keys [request]} (request-url "/sync/graph-1/snapshot/stream")]
          (is (nil? (storage/get-checksum sql)))
          (-> (p/let [response (sync-handler/handle-http self request)
                      payload (.arrayBuffer response)
                      rows (snapshot/finalize-framed-buffer (js/Uint8Array. payload))]
                (is (= 200 (.-status response)))
                (is (= "0" (.get (.-headers response) "x-snapshot-t")))
                (is (= checksum (.get (.-headers response) "x-snapshot-checksum")))
                (is (= checksum (storage/get-checksum sql)))
                (with-memory-sql
                  (fn [downloaded-sql]
                    (storage/init-schema! downloaded-sql)
                    (#'sync-handler/import-snapshot-rows! downloaded-sql "kvs" rows)
                    (is (= checksum (sync-checksum/recompute-checksum
                                     @(storage/open-conn downloaded-sql)))))))
              (p/catch (fn [error] (is false (str error))))
              (p/finally done)))))))

(deftest snapshot-download-uses-gzip-encoding-when-compression-supported-test
  (async done
         (let [sql (empty-sql)
               conn (d/create-conn db-schema/schema)
               self #js {:env #js {}
                         :conn conn
                         :schema-ready true
                         :sql sql}
               {:keys [request url]} (request-url)
               expected-url "http://localhost/sync/graph-1/snapshot/stream"
               original-compression-stream (.-CompressionStream js/globalThis)
               restore! #(aset js/globalThis "CompressionStream" original-compression-stream)]
           (aset js/globalThis
                 "CompressionStream"
                 (passthrough-compression-stream-constructor))
           (-> (p/let [resp (sync-handler/handle {:self self
                                                  :request request
                                                  :url url
                                                  :route {:handler :sync/snapshot-download}})
                       text (.text resp)
                       body (js->clj (js/JSON.parse text) :keywordize-keys true)]
                 (is (= 200 (.-status resp)))
                 (is (= true (:ok body)))
                 (is (= 0 (:t body)))
                 (is (= "stream/graph-1.snapshot" (:key body)))
                 (is (= expected-url (:url body)))
                 (is (= "gzip" (:content-encoding body))))
               (p/then (fn []
                         (restore!)
                         (done)))
               (p/catch (fn [error]
                          (restore!)
                          (is false (str error))
                          (done)))))))

(deftest snapshot-download-omits-gzip-encoding-when-disabled-in-env-test
  (async done
         (let [sql (empty-sql)
               conn (d/create-conn db-schema/schema)
               self #js {:env #js {"DB_SYNC_SNAPSHOT_STREAM_GZIP" "false"}
                         :conn conn
                         :schema-ready true
                         :sql sql}
               {:keys [request url]} (request-url)]
           (-> (p/let [resp (sync-handler/handle {:self self
                                                  :request request
                                                  :url url
                                                  :route {:handler :sync/snapshot-download}})
                       text (.text resp)
                       body (js->clj (js/JSON.parse text) :keywordize-keys true)]
                 (is (= 200 (.-status resp)))
                 (is (= true (:ok body)))
                 (is (= 0 (:t body)))
                 (is (not (contains? body :content-encoding)))
                 (done))
               (p/then (fn []
                         nil))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest snapshot-download-stream-route-returns-framed-kvs-rows-test
  (async done
         (let [rows [[1 "row-1" nil]
                     [2 "row-2" nil]]
               sql (empty-sql)
               conn (d/create-conn db-schema/schema)
               self #js {:env #js {}
                         :conn conn
                         :schema-ready true
                         :sql sql}
               {:keys [request]} (request-url "/sync/graph-1/snapshot/stream?graph-id=graph-1")
               original-compression-stream (.-CompressionStream js/globalThis)
               restore! #(aset js/globalThis "CompressionStream" original-compression-stream)]
           (aset js/globalThis
                 "CompressionStream"
                 (passthrough-compression-stream-constructor))
           (-> (p/with-redefs [storage/snapshot-index (fn [_sql]
                                                       {:metadata-rows [(first rows)] :node-addresses [2]})
                               storage/snapshot-node-page (fn [_sql _addresses _max-bytes] [(second rows)])]
                 (p/let [resp (sync-handler/handle-http self request)
                         encoding (.get (.-headers resp) "content-encoding")
                         content-type (.get (.-headers resp) "content-type")
                         buf (.arrayBuffer resp)
                         payload (js/Uint8Array. buf)
                         rows (snapshot/finalize-framed-buffer payload)
                         addrs (mapv first rows)]
                 (is (= 200 (.-status resp)))
                 (is (= "gzip" encoding))
                 (is (= "application/transit+json" content-type))
                 (is (= 2 (count rows)))
                 (is (= (sort addrs) addrs))
                 (is (every? (fn [[addr content _addresses]]
                               (and (int? addr)
                                    (string? content)))
                             rows)))
                 (is (= [[1 "row-1" nil]
                         [2 "row-2" nil]]
                        rows)))
               (p/then (fn []
                         (restore!)
                         (done)))
               (p/catch (fn [error]
                          (restore!)
                          (is false (str error))
                          (done)))))))

(deftest snapshot-download-stream-route-returns-uncompressed-framed-kvs-rows-when-disabled-in-env-test
  (async done
         (let [rows [[1 "row-1" nil]
                     [2 "row-2" nil]]
               sql (empty-sql)
               conn (d/create-conn db-schema/schema)
               self #js {:env #js {"DB_SYNC_SNAPSHOT_STREAM_GZIP" "false"}
                         :conn conn
                         :schema-ready true
                         :sql sql}
               {:keys [request]} (request-url "/sync/graph-1/snapshot/stream?graph-id=graph-1")]
           (-> (p/with-redefs [storage/snapshot-index (fn [_sql]
                                                       {:metadata-rows [(first rows)] :node-addresses [2]})
                               storage/snapshot-node-page (fn [_sql _addresses _max-bytes] [(second rows)])]
                 (p/let [resp (sync-handler/handle-http self request)
                         encoding (.get (.-headers resp) "content-encoding")
                         content-type (.get (.-headers resp) "content-type")
                         buf (.arrayBuffer resp)
                         payload (js/Uint8Array. buf)
                         rows (snapshot/finalize-framed-buffer payload)
                         addrs (mapv first rows)]
                   (is (= 200 (.-status resp)))
                   (is (nil? encoding))
                   (is (= "application/transit+json" content-type))
                   (is (= 2 (count rows)))
                   (is (= (sort addrs) addrs))
                   (is (= [[1 "row-1" nil]
                           [2 "row-2" nil]]
                          rows))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest ensure-schema-fallback-probes-existing-tables-test
  (async done
         (let [self #js {:sql (empty-sql)}
               schema-probes (atom [])
               {:keys [request url]} (request-url "/sync/graph-1/pull?graph-id=graph-1&since=0")]
           (-> (p/with-redefs [storage/init-schema! (fn [_]
                                                      (throw (js/Error. "ddl rejected")))
                               common/sql-exec (fn [_ sql-str & _args]
                                                 (swap! schema-probes conj sql-str)
                                                 #js [])
                               storage/get-t (fn [_] 7)
                               storage/get-checksum (fn [_] "0000000000000001")
                               sync-handler/current-checksum (fn [_] "checksum-ok")]
                 (p/let [resp (sync-handler/handle {:self self
                                                    :request request
                                                    :url url
                                                    :route {:handler :sync/pull}})
                         text (.text resp)
                         body (js->clj (js/JSON.parse text) :keywordize-keys true)
                         probe-set (set @schema-probes)]
                   (is (= 200 (.-status resp)))
                   (is (= 7 (:t body)))
                   (is (= "checksum-ok" (:checksum body)))
                   (is (contains? probe-set "select 1 from kvs limit 1"))
                   (is (contains? probe-set "select t, tx, outliner_op, tx_id from tx_log limit 1"))
                   (is (contains? probe-set "select 1 from sync_meta limit 1"))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest sync-repair-blocks-http-route-is-not-found-test
  (let [{:keys [self]} (make-server-self)
        {:keys [request]} (request-url "/sync/graph-1/repair/blocks?graph-id=graph-1")]
    (is (= 404 (.-status (sync-handler/handle-http self request))))))

(deftest tx-batch-rejects-stale-lookup-entity-updates-test
  (testing "stale lookup-ref entity updates reject the tx batch"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          missing-uuid (random-uuid)
          created-uuid (random-uuid)
          tx-data [[:db/add [:block/uuid missing-uuid] :block/title "stale" 1]
                   [:db/add [:block/uuid missing-uuid] :block/updated-at 1773188050934 1]
                   [:db/add "temp-1" :block/uuid created-uuid 2]
                   [:db/add "temp-1" :block/title "ok" 2]]
          tx-entry {:tx (protocol/tx->transit tx-data)
                    :outliner-op :save-block}
          response (with-redefs [ws/broadcast! (fn [& _] nil)]
                     (sync-handler/handle-tx-batch! self nil [tx-entry] 0))]
      (is (= "tx/reject" (:type response)))
      (is (= "db transact failed" (:reason response)))
      (is (= 0 (:t response)))
      (is (= [missing-uuid] (:missing-block-uuids response)))
      (is (nil? (d/entity @conn [:block/uuid created-uuid])))
      (is (nil? (d/entity @conn [:block/uuid missing-uuid])))
      (let [pull-response (sync-handler/pull-response self 0)]
        (is (= "pull/ok" (:type pull-response)))
        (is (empty? (:txs pull-response)))))))

(deftest remote-hard-delete-wins-over-offline-status-update-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            self #js {:sql sql :conn conn :schema-ready true}
            block-uuid (random-uuid)
            status-entry {:tx-id (random-uuid)
                          :outliner-op :set-block-property
                          :tx (protocol/tx->transit
                               [[:db/add [:block/uuid block-uuid]
                                 :logseq.property/status :logseq.property/status.done]])}
            delete-entry {:tx-id (random-uuid)
                          :outliner-op :delete-blocks
                          :tx (protocol/tx->transit
                               [[:db/retractEntity [:block/uuid block-uuid]]])}]
        (d/transact! conn [{:block/uuid block-uuid :block/title "Offline task"}])
        (let [base (storage/get-t sql)]
          (with-redefs [ws/broadcast! (fn [& _] nil)]
            (let [deleted (sync-handler/handle-tx-batch! self nil [delete-entry] base)
                  t (:t deleted)
                  stale (sync-handler/handle-tx-batch! self nil [status-entry] base)
                  journal (sync-handler/pull-response self base)
                  retried (sync-handler/handle-tx-batch! self nil [status-entry] t)]
              (is (= "tx/batch/ok" (:type deleted)))
              (is (= {:type "tx/reject" :reason "stale" :t t} stale))
              (is (= [(:tx-id delete-entry)] (mapv :tx-id (:txs journal))))
              (is (= "tx/reject" (:type retried)))
              (is (= t (storage/get-t sql)))
              (is (nil? (d/entity @(storage/open-conn sql) [:block/uuid block-uuid]))))))))))

(deftest tx-batch-adds-request-context-to-transact-meta-test
  (testing "graph id and client revision should be present in transact failure diagnostics"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          tx-metas (atom [])
          tx-entry {:tx (protocol/tx->transit [[:db/add -1 :block/title "context"]])
                    :outliner-op :save-block}
          response (with-redefs [ws/broadcast! (fn [& _] nil)]
                     (d/listen! conn ::capture-request-context-tx-meta
                                (fn [tx-report]
                                  (swap! tx-metas conj (:tx-meta tx-report))))
                     (try
                       (sync-handler/handle-tx-batch!
                        self
                        nil
                        [tx-entry]
                        0
                        {:graph-id "graph-context"
                         :client-revision "revision-context"})
                       (finally
                         (d/unlisten! conn ::capture-request-context-tx-meta))))]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (some #(= {:op :apply-client-tx
                     :outliner-op :save-block
                     :graph-id "graph-context"
                     :client-revision "revision-context"}
                    (select-keys % [:op :outliner-op :graph-id :client-revision]))
                @tx-metas)))))

(deftest tx-batch-rejects-move-blocks-when-target-is-missing-test
  (testing "move-blocks against a block missing on the server should request client repair"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          page-uuid (random-uuid)
          parent-uuid (random-uuid)
          missing-block-uuid (random-uuid)
          _ (d/transact! conn [{:block/uuid page-uuid
                                :block/name "stale-move-page"
                                :block/title "stale-move-page"}
                               {:block/uuid parent-uuid
                                :block/title "existing-parent"
                                :block/order "a0"
                                :block/parent [:block/uuid page-uuid]
                                :block/page [:block/uuid page-uuid]}])
          t-before (storage/get-t sql)
          checksum-before (storage/get-checksum sql)
          tx-id (random-uuid)
          tx-entry {:tx-id tx-id
                    :tx (protocol/tx->transit
                         [[:db/retract [:block/uuid missing-block-uuid]
                           :block/parent
                           [:block/uuid page-uuid]
                           537062408]
                          [:db/add [:block/uuid missing-block-uuid]
                           :block/parent
                           [:block/uuid parent-uuid]
                           537062408]
                          [:db/retract [:block/uuid missing-block-uuid]
                           :block/order
                           "a0"
                           537062408]
                          [:db/add [:block/uuid missing-block-uuid]
                           :block/order
                           "a3"
                           537062408]])
                    :outliner-op :move-blocks}
          changed-messages (atom [])
          response (with-redefs [ws/broadcast! (fn [_self _sender payload]
                                                 (swap! changed-messages conj payload))]
                     (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))]
      (is (= "tx/reject" (:type response)))
      (is (= "db transact failed" (:reason response)))
      (is (= t-before (:t response)))
      (is (= tx-id (:failed-tx-id response)))
      (is (= [missing-block-uuid] (:missing-block-uuids response)))
      (is (= checksum-before (storage/get-checksum sql)))
      (is (empty? (storage/fetch-tx-since sql t-before)))
      (is (empty? @changed-messages)))))

(deftest tx-batch-delete-blocks-ignores-redundant-updates-and-deletes-descendants-test
  (testing "delete-blocks should retract current descendants even when tx-data omits them"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          page-uuid (random-uuid)
          parent-uuid (random-uuid)
          child-uuid (random-uuid)
          property-value-uuid (random-uuid)
          now 1783043128375
          _ (d/transact! conn [{:db/ident :user.property/sync-report}
                               {:block/uuid page-uuid
                                :block/name "delete-descendants-page"
                                :block/title "delete-descendants-page"
                                :block/created-at now
                                :block/updated-at now}
                               {:block/uuid parent-uuid
                                :block/title "parent"
                                :block/parent [:block/uuid page-uuid]
                                :block/page [:block/uuid page-uuid]
                                :block/order "a0"
                                :block/created-at now
                                :block/updated-at now}
                               {:block/uuid child-uuid
                                :block/title "child"
                                :block/parent [:block/uuid parent-uuid]
                                :block/page [:block/uuid page-uuid]
                                :block/order "a1"
                                :block/created-at now
                                :block/updated-at now}
                               {:block/uuid property-value-uuid
                                :block/title "property value"
                                :block/parent [:block/uuid child-uuid]
                                :block/page [:block/uuid page-uuid]
                                :block/order "a4"
                                :logseq.property/created-from-property :user.property/sync-report
                                :block/created-at now
                                :block/updated-at now}])
          t-before (storage/get-t sql)
          tx-entry {:tx (protocol/tx->transit
                         [[:db/add [:block/uuid child-uuid]
                           :block/parent
                           [:block/uuid page-uuid]
                           537866038]
                          [:db/add [:block/uuid property-value-uuid]
                           :block/updated-at
                           (inc now)
                           537866038]
                          [:db/retractEntity [:block/uuid parent-uuid]]
                          [:db/retractEntity [:block/uuid child-uuid]]])
                    :outliner-op :delete-blocks}
          response (with-redefs [ws/broadcast! (fn [& _] nil)]
                     (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (nil? (d/entity @conn [:block/uuid parent-uuid])))
      (is (nil? (d/entity @conn [:block/uuid child-uuid])))
      (is (nil? (d/entity @conn [:block/uuid property-value-uuid]))))))

(deftest tx-batch-delete-blocks-keeps-children-moved-out-of-deleted-block-test
  (doseq [move-form [:lookup :map-tempid :vector-tempid :large-delete-first]]
    (testing (name move-form)
      (with-memory-sql
        (fn [sql]
          (let [conn (storage/open-conn sql)
                self #js {:sql sql :conn conn :schema-ready true}
                page-uuid (random-uuid)
                prev-uuid (random-uuid)
                merged-uuid (random-uuid)
                moved-uuid (random-uuid)
                grandchild-uuid (random-uuid)
                concurrent-child-uuid (random-uuid)
                now 1783043128375
                block (fn [uuid parent-uuid order]
                        {:block/uuid uuid
                         :block/title (str uuid)
                         :block/parent [:block/uuid parent-uuid]
                         :block/page [:block/uuid page-uuid]
                         :block/order order
                         :block/created-at now
                         :block/updated-at now})
                page-ref [:block/uuid page-uuid]
                prev-ref [:block/uuid prev-uuid]
                moved-ref [:block/uuid moved-uuid]
                delete-op [:db/retractEntity [:block/uuid merged-uuid]]
                move-op [:db/add moved-ref :block/parent prev-ref 537866038]
                tx-data (case move-form
                          :lookup [[:db/retract page-ref :block/updated-at now 537866038]
                                   [:db/add page-ref :block/updated-at (inc now) 537866038]
                                   move-op
                                   delete-op]
                          :map-tempid [{:db/id "moved" :block/uuid moved-uuid :block/parent prev-ref}
                                       delete-op]
                          :vector-tempid [[:db/add "moved" :block/uuid moved-uuid]
                                          [:db/add "moved" :block/parent prev-ref]
                                          delete-op]
                          :large-delete-first (conj (into [delete-op]
                                                          (map (fn [offset]
                                                                 [:db/add page-ref :block/updated-at (+ now offset)]))
                                                          (range 1 525))
                                                    move-op))
                upload! (fn [outliner-op tx]
                          (with-redefs [ws/broadcast! (fn [& _] nil)]
                            (sync-handler/handle-tx-batch!
                             self nil [{:tx (protocol/tx->transit tx) :outliner-op outliner-op}]
                             (storage/get-t sql))))]
            (d/transact! conn [{:block/uuid page-uuid
                               :block/name "merge-into-prev-page"
                               :block/title "merge-into-prev-page"
                               :block/created-at now
                               :block/updated-at now}
                              (block prev-uuid page-uuid "a0")
                              (block merged-uuid page-uuid "a1")
                              (block moved-uuid merged-uuid "a0")
                              (block grandchild-uuid moved-uuid "a0")
                              ;; Attached on the server only, unknown to the deleting client.
                              (block concurrent-child-uuid merged-uuid "a1")])
            (is (= "tx/batch/ok" (:type (upload! :delete-blocks tx-data))))
            (is (nil? (d/entity @conn [:block/uuid merged-uuid])))
            (is (nil? (d/entity @conn [:block/uuid concurrent-child-uuid])))
            (is (= prev-uuid (-> (d/entity @conn moved-ref) :block/parent :block/uuid)))
            (is (= page-uuid (-> (d/entity @conn moved-ref) :block/page :block/uuid)))
            (is (= moved-uuid (-> (d/entity @conn [:block/uuid grandchild-uuid]) :block/parent :block/uuid)))
            (is (= "tx/batch/ok" (:type (upload! :save-block [[:db/add moved-ref :block/title "edited"]]))))
            (is (= "edited" (:block/title (d/entity @conn moved-ref))))))))))

(deftest tx-batch-canonicalizes-noncanonical-client-uuids-test
  (testing "a master-client user entity upserts the canonical actor identity"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          sub "cli-sync-stress-user"
          client-uuid (uuid sub)
          canonical-user-uuid (transit/uuid sub)
          page-uuid (random-uuid)]
      (d/transact! conn [{:block/uuid canonical-user-uuid
                          :block/title "Creator"
                          :block/name "Creator"
                          :logseq.property.user/name "Creator"
                          :logseq.property.user/email "creator@example.com"}])
      (let [before (storage/get-t sql)
            tx-entry {:tx (protocol/tx->transit
                           [[:db/add -1 :block/uuid page-uuid]
                            [:db/add -1 :block/name "canonical-client-page"]
                            [:db/add -1 :block/title "canonical client page"]
                            [:db/add -1 :logseq.property/created-by-ref "cli-sync-stress-user"]
                            [:db/add "cli-sync-stress-user" :block/uuid client-uuid]
                            [:db/add "cli-sync-stress-user" :block/title "Creator"]
                            [:db/add "cli-sync-stress-user" :block/name "Creator"]
                            [:db/add "cli-sync-stress-user" :logseq.property.user/name "Creator"]
                            [:db/add "cli-sync-stress-user" :logseq.property.user/email "creator@example.com"]])
                      :outliner-op :insert-blocks}
            response (with-redefs [ws/broadcast! (fn [& _] nil)]
                       (sync-handler/handle-tx-batch! self nil [tx-entry] before))]
        (is (= "tx/batch/ok" (:type response)))
        (is (= 1 (count (d/datoms @conn :avet :block/uuid canonical-user-uuid))))
        (is (= 1 (count (filter (fn [datom]
                                  (and (= :logseq.property.user/email (.-a datom))
                                       (= "creator@example.com" (.-v datom))))
                                (d/datoms @conn :eavt)))))))))

(deftest tx-batch-keeps-created-by-ref-lookup-payload-test
  (testing "created-by lookup payload is preserved for save-block tx"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          page-uuid (random-uuid)
          missing-user-uuid (random-uuid)
          missing-user-ref [:block/uuid missing-user-uuid]
          tx-entry {:tx (protocol/tx->transit [[:db/add -1 :block/uuid page-uuid]
                                               [:db/add -1 :block/name "created-by-sanitize-page"]
                                               [:db/add -1 :block/title "created-by-sanitize-page"]
                                               [:db/add -1 :logseq.property/created-by-ref missing-user-ref]])
                    :outliner-op :save-block}
          response (with-redefs [ws/broadcast! (fn [& _] nil)]
                     (sync-handler/handle-tx-batch! self nil [tx-entry] 0))
          page (d/entity @conn [:block/uuid page-uuid])]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (= 1 (:t response)))
      (is (some? page))
      (is (= "created-by-sanitize-page" (:block/title page)))
      (is (= missing-user-ref (:logseq.property/created-by-ref page))))))

(deftest tx-batch-rejects-missing-page-ref-lookups-test
  (testing "missing page refs/tags lookup refs reject create-page tx"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          page-uuid (random-uuid)
          missing-ref-uuid (random-uuid)
          missing-tag-uuid (random-uuid)
          missing-user-uuid (random-uuid)
          tx-entry {:tx (protocol/tx->transit [[:db/add -1 :block/uuid page-uuid]
                                               [:db/add -1 :block/name "optional-ref-sanitize-page"]
                                               [:db/add -1 :block/title "optional-ref-sanitize-page"]
                                               [:db/add -1 :block/refs [:block/uuid missing-ref-uuid]]
                                               [:db/add -1 :block/tags [:block/uuid missing-tag-uuid]]
                                               [:db/add -1 :logseq.property/created-by-ref [:block/uuid missing-user-uuid]]])
                    :outliner-op :create-page}
          response (with-redefs [ws/broadcast! (fn [& _] nil)]
                     (sync-handler/handle-tx-batch! self nil [tx-entry] 0))
          page (d/entity @conn [:block/uuid page-uuid])]
      (is (= "tx/reject" (:type response)))
      (is (= "db transact failed" (:reason response)))
      (is (= 0 (:t response)))
      (is (nil? page)))))

(deftest tx-batch-rejects-while-snapshot-upload-is-in-progress-test
  (let [sql (test-sql/make-sql)
        conn (d/create-conn db-schema/schema)
        self #js {:sql sql
                  :conn conn
                  :schema-ready true}
        tx-data [[:db/add -1 :block/title "blocked"]]
        tx-entry {:tx (protocol/tx->transit tx-data)
                  :outliner-op :save-block}
        response (with-redefs [storage/get-meta (fn [_ k]
                                                  (when (= :snapshot-uploading? k)
                                                    "true"))]
                   (sync-handler/handle-tx-batch! self nil [tx-entry] 0))]
    (is (= "tx/reject" (:type response)))
    (is (= "snapshot upload in progress" (:reason response)))
    (is (true? (:retryable response)))))

(defn- test-snapshot []
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)]
        (d/transact! conn [{:block/uuid (random-uuid)
                            :block/name "source"
                            :block/title "Source"}])
        (d/store @conn)
        (let [{:keys [metadata-rows node-addresses]} (storage/snapshot-index sql)]
          [(into metadata-rows (mapcat #(storage/snapshot-node-page sql [%] 1024)) node-addresses)
           (sync-checksum/recompute-checksum @conn)])))))

(deftest legacy-partial-snapshot-resumes-only-while-unpublished-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [[rows checksum] (test-snapshot)
                  self #js {:sql sql :env #js {"DB" #js {}}}
                  ready (atom true)
                  url (str "http://localhost/sync/graph-1/snapshot/upload?reset=false&finished=true&checksum=" checksum)
                  finish (fn []
                           (let [body (#'sync-handler/frame-bytes (snapshot/encode-rows (vec (rest rows))))]
                             (sync-handler/handle-http self (js/Request. url #js {:method "POST" :body body}))))]
              ;; A previous worker committed the first batch without the uploading marker.
              (storage/init-schema! sql)
              (#'sync-handler/import-snapshot-rows! sql "kvs" [(first rows)])
              (storage/set-t! sql 0)
              (p/with-redefs [index/<graph-sync-settings (fn [_ _] (p/resolved {:graph-ready-for-use? @ready}))
                              sync-handler/<set-graph-ready-for-use! (fn [_ _ value] (reset! ready value))]
                (p/let [published (finish)]
                  (is (= 409 (.-status published)))
                  (is (nil? (storage/get-checksum sql)))
                  (reset! ready false)
                  (p/let [resumed (finish)
                          repeat-request (finish)]
                    (is (= 200 (.-status resumed)))
                    (is (true? @ready))
                    (is (= checksum (storage/get-checksum sql)))
                    (is (= 409 (.-status repeat-request)))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest snapshot-checksum-mismatch-keeps-the-graph-unpublished-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [[rows checksum] (test-snapshot)
                  self #js {:sql sql}
                  ready (atom false)
                  receipt (random-uuid)
                  base (str "http://localhost/sync/graph-1/snapshot/upload?finished=true&receipt=" receipt)
                  upload (fn [reset? claimed rows]
                           (let [url (js/URL. (str base "&reset=" reset? "&checksum=" claimed))
                                 body (#'sync-handler/frame-bytes (snapshot/encode-rows rows))
                                 request (js/Request. url #js {:method "POST" :body body})]
                             (sync-handler/handle-http self request)))]
              (p/with-redefs [sync-handler/<set-graph-ready-for-use!
                              (fn [_self _graph-id ready?]
                                (reset! ready ready?)
                                (p/resolved true))]
                (p/let [rejected (upload true "0000000000000000" rows)]
                  (is (= 400 (.-status rejected)))
                  (is (false? @ready))
                  (is (nil? (storage/get-checksum sql)))
                  (is (nil? (storage/get-meta sql :snapshot-upload-receipt)))
                  (is (= 0 (storage/get-t sql)))
                  (p/let [accepted (upload false (string/upper-case checksum) [])]
                    (is (= 200 (.-status accepted)))
                    (is (true? @ready))
                    (is (= checksum (:checksum (sync-handler/pull-response self 0))))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest reset-during-snapshot-checksum-validation-cancels-publication-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [[rows checksum] (test-snapshot)
                  self #js {:sql sql :state #js {:storage #js {} :getWebSockets (fn [] #js [])}}
                  started (p/deferred)
                  finish-validation (p/deferred)
                  ready (atom false)
                  body (#'sync-handler/frame-bytes (snapshot/encode-rows rows))
                  upload (js/Request. (str "http://localhost/snapshot/upload?graph-id=fixture"
                                           "&reset=true&finished=true&checksum=" checksum)
                                      #js {:method "POST" :body body})
                  reset (js/Request. "http://localhost/admin/reset" #js {:method "DELETE"})]
              (p/with-redefs [sync-checksum/<recompute-checksum
                              (fn [_db signal]
                                (p/resolve started signal)
                                finish-validation)
                              sync-handler/<set-graph-ready-for-use!
                              (fn [_self _graph-id ready?]
                                (reset! ready ready?)
                                (p/resolved true))]
                (let [pending (sync-handler/handle-http self upload)]
                  (p/let [^js signal started
                          reset-response (sync-handler/handle-http self reset)]
                    (is (= 200 (.-status reset-response)))
                    (is (true? (.-aborted signal)))
                    (p/resolve finish-validation checksum)
                    (p/let [upload-response pending]
                      (is (= 409 (.-status upload-response)))
                      (is (false? @ready))
                      (is (nil? (storage/get-checksum sql))))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest published-snapshot-without-checksum-is-anchored-test
  (async done
    (-> (with-memory-sql-async
          (fn [sql]
            (let [[rows checksum] (test-snapshot)
                  self #js {:sql sql}
                  url (js/URL. "http://localhost/sync/graph-1/snapshot/upload?reset=true&finished=true")
                  body (#'sync-handler/frame-bytes (snapshot/encode-rows rows))
                  request (js/Request. url #js {:method "POST" :body body})]
              (p/with-redefs [sync-handler/<set-graph-ready-for-use!
                              (fn [_self _graph-id ready?]
                                (when ready?
                                  (is (= checksum (storage/get-checksum sql))))
                                (p/resolved true))]
                (p/let [response (sync-handler/handle {:self self
                                                       :request request
                                                       :url url
                                                       :route {:handler :sync/snapshot-upload}})]
                  (is (= 200 (.-status response)))
                  (let [pull (sync-handler/pull-response self 0)]
                    (is (= 0 (:t pull)))
                    (is (empty? (:txs pull)))
                    (is (= checksum (:checksum pull))))
                  ;; Also reopen an already published snapshot written by an old server.
                  (common/sql-exec sql "delete from sync_meta where key = 'checksum'")
                  (let [reopened #js {:sql sql}]
                    (p/let [ready? (sync-handler/<ready-for-sync? reopened "graph-1")]
                      (let [pull (sync-handler/pull-response reopened 0)]
                        (is ready?)
                        (is (= 0 (:t pull)))
                        (is (= checksum (:checksum pull) (storage/get-checksum sql)))))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest multipart-snapshot-blocks-sync-writes-until-finalized-test
  (async done
         (-> (with-memory-sql-async
               (fn [sql]
                 (let [self #js {:sql sql
                                 :env #js {"DB_SYNC_SNAPSHOT_STREAM_GZIP" false}
                                 :state #js {:getWebSockets (fn [] #js [])}}
                       block-uuid (random-uuid)
                       entry {:tx-id (random-uuid)
                              :tx (protocol/tx->transit [{:block/uuid block-uuid
                                                          :block/title "Pending edit"}])}
                       [rows checksum] (test-snapshot)
                       [addr content addresses] (first rows)
                       metadata (reduce (fn [data k] (update data k str))
                                        (common/read-transit content)
                                        [:eavt :aevt :avet])
                       root [addr (common/write-transit metadata) addresses]
                       leaf (last rows)
                       frame (fn [rows] (#'sync-handler/frame-bytes (snapshot/encode-rows rows)))
                       upload! (fn [params body]
                                 (let [url (js/URL. (str "http://localhost/sync/graph-1/snapshot/upload?" params))
                                       request (js/Request. url #js {:method "POST" :body body})]
                                   (sync-handler/handle {:self self
                                                         :request request
                                                         :url url
                                                         :route {:handler :sync/snapshot-upload}})))]
                   (p/with-redefs [sync-handler/<set-graph-ready-for-use!
                                   (fn [_self _graph-id ready?]
                                     (when ready?
                                       (is (= checksum (storage/get-checksum sql)))
                                       (is (false? (sync-handler/snapshot-upload-finished? self))))
                                     (p/resolved true))]
                     (p/let [unstarted (upload! "reset=false&finished=false" (frame [root]))
                             _ (is (= 409 (.-status unstarted)))
                             first-response (upload! "reset=true&finished=false"
                                                     (frame (vec (butlast (rest rows)))))
                             blocked (sync-handler/handle-tx-batch! self nil [entry] 0)
                             _ (is (= 200 (.-status first-response)))
                             _ (is (= {:type "tx/reject" :reason "snapshot upload in progress"
                                       :retryable true :t 0}
                                      blocked))
                             _ (is (empty? (storage/fetch-tx-since sql 0)))
                             stream-request (js/Request. "http://localhost/sync/graph-1/snapshot/stream")
                             stream-response (sync-handler/handle-http self stream-request)
                             _ (is (= 409 (.-status stream-response)))
                             final-params (str "reset=false&finished=true&checksum=" checksum)
                             missing-root-response (upload! final-params (js/Uint8Array. 0))
                             _ (is (= 400 (.-status missing-root-response)))
                             _ (is (nil? (storage/get-checksum sql)))
                             missing-leaf-response (upload! final-params (frame [root]))
                             _ (is (= 400 (.-status missing-leaf-response)))
                             _ (is (false? (sync-handler/snapshot-upload-finished? self)))
                             _ (is (nil? (storage/get-checksum sql)))
                             final-response (upload! final-params (frame [leaf]))
                             late-part (upload! "reset=false&finished=false" (frame [root]))
                             downloaded (sync-handler/handle-http self stream-request)
                             payload (.arrayBuffer downloaded)
                             downloaded-rows (snapshot/finalize-framed-buffer (js/Uint8Array. payload))]
                       (is (= 200 (.-status final-response)))
                       (is (= 409 (.-status late-part)))
                       (is (= checksum (storage/get-checksum sql)))
                       (is (= (into [root] (rest rows)) downloaded-rows))
                       (let [accepted (sync-handler/handle-tx-batch! self nil [entry] 0)
                             journal (storage/fetch-tx-since sql 0)
                             retry-params (str "reset=true&finished=true&checksum=" checksum)]
                         (is (= "tx/batch/ok" (:type accepted)))
                         (is (= (:tx-id entry) (:tx-id (first (:txs accepted)))))
                         (p/let [replayed (upload! retry-params (frame rows))
                                 _ (is (= 409 (.-status replayed)))
                                 _ (common/sql-exec sql "delete from sync_meta where key = ?" "snapshot-uploading?")
                                 replayed-legacy (upload! retry-params (frame rows))]
                           (is (= 409 (.-status replayed-legacy)))
                           (is (= 1 (storage/get-t sql)))
                           (is (= journal (storage/fetch-tx-since sql 0)))
                           (is (= (:checksum accepted) (storage/get-checksum sql)))
                           (is (= "Pending edit"
                                  (:block/title (d/entity @(storage/open-conn sql)
                                                          [:block/uuid block-uuid])))))))))))
             (p/then (fn [] (done)))
             (p/catch (fn [error]
                        (is false (str error))
                        (done))))))

(deftest concurrent-snapshot-reset-cannot-change-an-index-being-published-test
  (async done
    (-> (with-memory-sql-async
         (fn [sql]
           (let [self #js {:sql sql}
                 [rows checksum] (test-snapshot)
                 reached-d1 (volatile! nil)
                 resume-d1 (volatile! nil)
                 reached (js/Promise. (fn [resolve _] (vreset! reached-d1 resolve)))
                 resumed (js/Promise. (fn [resolve _] (vreset! resume-d1 resolve)))
                 upload (fn [params batch]
                          (let [request (js/Request. (str "http://localhost/sync/graph-1/snapshot/upload?" params)
                                                     #js {:method "POST"
                                                          :body (#'sync-handler/frame-bytes
                                                                 (snapshot/encode-rows batch))})]
                            (sync-handler/handle-http self request)))]
             (p/with-redefs [sync-handler/<set-graph-ready-for-use!
                             (fn [_self _graph-id ready?]
                               (if ready?
                                 (do (@reached-d1 nil) resumed)
                                 (p/resolved true)))]
               (let [primary (upload (str "reset=true&finished=true&checksum=" checksum) rows)]
                 (p/let [_ reached
                         blocked (p/finally
                                  (upload "reset=true&finished=false" [[42 "racing reset" nil]])
                                  #(@resume-d1 true))
                         result primary]
                   (is (= 409 (.-status blocked)))
                   (is (= 200 (.-status result)))
                   (is (sync-handler/snapshot-upload-finished? self))
                   (is (= checksum (storage/get-checksum sql)
                          (sync-checksum/recompute-checksum @(storage/open-conn sql))))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest snapshot-receipt-resumes-publication-after-losing-the-d1-reply-test
  (async done
    (-> (with-memory-sql-async
         (fn [sql]
           (let [[rows checksum] (test-snapshot)
                 receipt (str (random-uuid))
                 status-url "http://localhost/sync/graph-1/snapshot/upload?receipt="
                 upload (js/Request. (str status-url receipt "&finished=true&checksum=" checksum)
                                     #js {:method "POST"
                                          :body (#'sync-handler/frame-bytes (snapshot/encode-rows rows))})
                 retry (fn [receipt rows]
                         (js/Request. (str status-url receipt "&reset=false&finished=true&checksum=" checksum)
                                      #js {:method "POST"
                                           :body (#'sync-handler/frame-bytes (snapshot/encode-rows rows))}))
                 pull (js/Request. "http://localhost/sync/graph-1/pull?graph-id=graph-1&since=0")
                 publication-attempts (volatile! 0)]
             (p/with-redefs [sync-handler/<set-graph-ready-for-use!
                             (fn [_self _graph-id ready?]
                               (if (and ready? (= 1 (vswap! publication-attempts inc)))
                                 (p/rejected (js/Error. "Lost D1 result"))
                                 (p/resolved true)))]
               (p/let [failed (sync-handler/handle-http #js {:sql sql} upload)
                       reopened #js {:sql sql}
                       _ (is (= 500 (.-status failed)))
                       _ (is (= "publishing" (storage/get-meta sql :snapshot-uploading?)))
                       _ (is (false? (sync-handler/snapshot-upload-finished? reopened)))
                       wrong (sync-handler/handle-http reopened (js/Request. (str status-url (random-uuid))))
                       _ (is (= 404 (.-status wrong)))
                       wrong-post (sync-handler/handle-http reopened (retry (random-uuid) []))
                       _ (is (= 409 (.-status wrong-post)))
                       with-rows (sync-handler/handle-http reopened (retry receipt rows))
                       _ (is (= 409 (.-status with-rows)))
                       _ (is (= 1 @publication-attempts))
                       finalized (sync-handler/handle-http reopened (retry receipt []))
                       _ (is (= 200 (.-status finalized)))
                       result-of-retry (json-body finalized)
                       _ (is (= {:ok true :count 0} result-of-retry))
                       status (sync-handler/handle-http reopened (js/Request. (str status-url receipt)))
                       confirmation (json-body status)
                       recovered (sync-handler/handle-http reopened pull)
                       result (json-body recovered)
                       foreign (sync-handler/handle-tx-batch! reopened nil
                                  [{:tx-id (random-uuid) :outliner-op :save-block
                                    :tx (protocol/tx->transit [])}] 0)
                       repeated (sync-handler/handle-http reopened (retry receipt []))
                       with-rows-after (sync-handler/handle-http reopened (retry receipt [[42 "new row" nil]]))]
                 (is (= 200 (.-status status)))
                 (is (= {:receipt receipt} confirmation))
                 (is (= 200 (.-status recovered)))
                 (is (= 2 @publication-attempts))
                 (is (sync-handler/snapshot-upload-finished? reopened))
                 (is (= 0 (:t result)))
                 (is (= 1 (:t foreign) (storage/get-t sql)))
                 (is (= 200 (.-status repeated)))
                 (is (= 409 (.-status with-rows-after)))
                 (is (= 2 @publication-attempts))
                 (is (= checksum (:checksum result)
                        (sync-checksum/recompute-checksum @(storage/open-conn sql)))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest tx-batch-applies-db-migration-entry-test
  (testing "db migration entries apply with migration transact semantics"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          tx-entry {:tx (protocol/tx->transit [[:db/add -1 :block/title "migration-only"]])
                    :outliner-op :db-migrate}
          tx-metas (atom [])
          _ (d/listen! conn ::capture-db-migrate-tx-meta
                       (fn [tx-report]
                         (swap! tx-metas conj (:tx-meta tx-report))))
          response (try
                     (with-redefs [ws/broadcast! (fn [& _] nil)]
                       (sync-handler/handle-tx-batch! self nil [tx-entry] 0))
                     (finally
                       (d/unlisten! conn ::capture-db-migrate-tx-meta)))]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (= 1 (:t response)))
      (is (some (fn [tx-meta]
                  (and (:db-migrate? tx-meta)
                       (:skip-validate-db? tx-meta)))
                @tx-metas))
      (is (= "migration-only"
             (:block/title (first (d/q '[:find [(pull ?e [:block/title]) ...]
                                    :where [?e :block/title "migration-only"]]
                                  @conn))))))))

(defn- large-block-insert-tx
  [page-uuid block-count]
  (vec
   (mapcat (fn [idx]
             (let [block-uuid (random-uuid)
                   eid (str block-uuid)]
               [[:db/add eid :block/uuid block-uuid idx]
                [:db/add eid :block/title (str "large-op-block-" idx) idx]
                [:db/add eid :block/page [:block/uuid page-uuid] idx]
                [:db/add eid :block/parent [:block/uuid page-uuid] idx]
                [:db/add eid :block/order "a0" idx]
                [:db/add eid :block/created-at idx idx]
                [:db/add eid :block/updated-at idx idx]]))
           (range block-count))))

(defn- block-title-prefix-count
  [db prefix]
  (->> (d/datoms db :avet :block/title)
       (filter (fn [datom]
                 (string/starts-with? (:v datom) prefix)))
       count))

(deftest tx-batch-applies-large-entry-in-ordered-chunks-test
  (testing "large tx entries are executed as ordered chunks while preserving final state"
    (with-memory-sql
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (storage/open-conn sql)
              page-uuid (random-uuid)
              _ (d/transact! conn [{:block/uuid page-uuid
                                    :block/name "large-op-page"
                                    :block/title "large-op-page"}])
              t-before (storage/get-t sql)
              block-count 1200
              tx-data (large-block-insert-tx page-uuid block-count)
              tx-entry {:tx (protocol/tx->transit tx-data)
                        :tx-id (random-uuid)
                        :outliner-op :insert-blocks}
              self #js {:sql sql
                        :conn conn
                        :schema-ready true}
              tx-report-count (atom 0)
              response (try
                         (d/listen! conn ::large-entry-chunks
                                    (fn [_tx-report]
                                      (swap! tx-report-count inc)))
                         (with-redefs [sync-checksum/recompute-checksum
                                       (fn [_db]
                                         (throw (ex-info "large tx should update checksum incrementally"
                                                         {:type :test/full-checksum-recompute})))
                                       ws/broadcast! (fn [& _] nil)]
                           (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))
                         (finally
                           (d/unlisten! conn ::large-entry-chunks)))]
          (is (= "tx/batch/ok" (:type response)))
          (is (number? (:t-before response)))
          (when (number? (:t-before response))
            (is (= (:txs response)
                   (storage/fetch-tx-since (.-sql self) (:t-before response)))))
          (is (> @tx-report-count 1))
          (is (= (+ t-before @tx-report-count) (:t response)))
          (is (= @tx-report-count (count (storage/fetch-tx-since sql t-before))))
          (is (every? #(= (:tx-id tx-entry) (:tx-id %))
                      (storage/fetch-tx-since sql t-before)))
          (is (= block-count
                  (block-title-prefix-count @conn "large-op-block-"))))))))

(deftest tx-batch-keeps-forward-parent-temp-id-with-its-creator-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            page (random-uuid)
            child (random-uuid)
            parent (random-uuid)
            page-ref [:block/uuid page]
            block-tx (fn [id uuid title parent-id]
                       [[:db/add id :block/uuid uuid]
                        [:db/add id :block/title title]
                        [:db/add id :block/parent parent-id]
                        [:db/add id :block/page page-ref]
                        [:db/add id :block/order "z0"]
                        [:db/add id :block/created-at 1]
                        [:db/add id :block/updated-at 1]])
            _ (d/transact! conn [{:block/uuid page :block/name "nested paste"
                                  :block/title "Nested paste"}])
            before (storage/get-t sql)
            items (vec (concat (block-tx (str child) child "Nested block" (str parent))
                               (large-block-insert-tx page 72)
                               (block-tx (str parent) parent "Pasted parent" page-ref)))
            expected (:db-after (d/with @conn items))
            entry {:tx-id (random-uuid) :outliner-op :insert-blocks
                   :tx (protocol/tx->transit items)}
            self #js {:sql sql :conn conn :schema-ready true}
            response (with-redefs [ws/broadcast! (fn [& _] nil)]
                       (sync-handler/handle-tx-batch! self nil [entry] before))]
        (is (= parent (-> (d/entity expected [:block/uuid child]) :block/parent :block/uuid)))
        (is (= "tx/batch/ok" (:type response)) (pr-str (dissoc response :txs)))
        (is (= parent (-> (d/entity @conn [:block/uuid child]) :block/parent :block/uuid)))
        (is (= 72 (block-title-prefix-count @conn "large-op-block-")))
        (is (= (sync-checksum/recompute-checksum @conn) (storage/get-checksum sql)))))))

(deftest tx-batch-keeps-tempids-in-entity-map-dependencies-test
  (doseq [form [:forward :reverse :nested]]
    (testing (name form)
      (with-memory-sql
        (fn [sql]
          (let [conn (storage/open-conn sql)
                page (random-uuid)
                child (random-uuid)
                parent (random-uuid)
                page-ref [:block/uuid page]
                block (fn [uuid title]
                        {:block/uuid uuid :block/title title :block/page page-ref
                         :block/order "z0" :block/created-at 1 :block/updated-at 1})
                child-map (block child "Child")
                parent-map (block parent "Parent")
                [first-item last-item]
                (case form
                  :forward
                  [(assoc child-map :block/parent (str parent))
                   (assoc parent-map :db/id (str parent) :block/parent page-ref)]

                  :reverse
                  [(assoc parent-map :block/parent page-ref :block/_parent [(str child)])
                   (assoc child-map :db/id (str child))]

                  :nested
                  [(assoc child-map :block/parent (str parent))
                   (assoc (block (random-uuid) "Root")
                          :block/parent page-ref :block/_parent
                          [(assoc parent-map :db/id (str parent))])])
                _ (d/transact! conn [{:block/uuid page :block/name "map paste" :block/title "Map paste"}])
                before (storage/get-t sql)
                items (vec (concat [first-item] (large-block-insert-tx page 72) [last-item]))
                expected (:db-after (d/with @conn items))
                entry {:tx-id (random-uuid) :outliner-op :insert-blocks
                       :tx (protocol/tx->transit items)}
                self #js {:sql sql :conn conn :schema-ready true}
                response (with-redefs [ws/broadcast! (fn [& _] nil)]
                           (sync-handler/handle-tx-batch! self nil [entry] before))]
            (is (= parent (-> (d/entity expected [:block/uuid child]) :block/parent :block/uuid)))
            (is (= "tx/batch/ok" (:type response)) (pr-str (dissoc response :txs)))
            (is (= parent (-> (d/entity @conn [:block/uuid child]) :block/parent :block/uuid)))
            (is (= (sync-checksum/recompute-checksum @conn) (storage/get-checksum sql)))))))))

(deftest tx-batch-keeps-required-attribute-replacements-in-one-chunk-test
  (doseq [form [:cas :entity-map :reverse-map]]
    (testing (name form)
      (with-memory-sql
        (fn [sql]
          (let [conn (storage/open-conn sql)
                page (random-uuid)
                target (random-uuid)
                parent (random-uuid)
                page-ref [:block/uuid page]
                target-ref [:block/uuid target]
                parent-ref [:block/uuid parent]
                block (fn [uuid title order]
                        {:block/uuid uuid :block/title title :block/page page-ref :block/parent page-ref
                         :block/order order :block/created-at 1 :block/updated-at 1})
                _ (d/transact! conn (create-graph/build-db-initial-data "{}"))
                _ (d/transact! conn [{:block/uuid page :block/name "required replacement"
                                      :block/title "Required replacement"}
                                     (block target "Target" "a0")
                                     (block parent "Destination" "a1")])
                before (storage/get-t sql)
                [retract replacement read-result wanted]
                (case form
                  :cas
                  [[:db/retract target-ref :block/updated-at 1]
                   [:db/cas target-ref :block/updated-at nil 2]
                   :block/updated-at 2]

                  :entity-map
                  [[:db/retract target-ref :block/updated-at 1]
                   {:db/id target-ref :block/updated-at 2}
                   :block/updated-at 2]

                  :reverse-map
                  [[:db/retract target-ref :block/parent page-ref]
                   {:db/id parent-ref :block/_parent [target-ref]}
                   #(-> % :block/parent :block/uuid) parent])
                items (vec (concat [retract] (large-block-insert-tx page 72) [replacement]))
                expected (:db-after (d/with @conn items))
                entry {:tx-id (random-uuid) :outliner-op :save-block :tx (protocol/tx->transit items)}
                self #js {:sql sql :conn conn :schema-ready true}
                response (with-redefs [ws/broadcast! (fn [& _] nil)]
                           (sync-handler/handle-tx-batch! self nil [entry] before))]
            (is (= wanted (read-result (d/entity expected target-ref))))
            (is (= "tx/batch/ok" (:type response)) (pr-str (dissoc response :txs)))
            (is (= wanted (read-result (d/entity @conn target-ref))))
            (is (= (sync-checksum/recompute-checksum @conn) (storage/get-checksum sql)))))))))

(deftest tx-batch-keeps-dependency-for-a-property-created-in-the-same-entry-test
  (doseq [schema-ops
          [(fn [id schema] [(assoc schema :db/id id)])
           (fn [id schema] (mapv (fn [[attr value]] [:db/add id attr value]) schema))]]
    (with-memory-sql
      (fn [sql]
        (let [conn (storage/open-conn sql)
              page (random-uuid)
              subject (random-uuid)
              target (random-uuid)
              property (random-uuid)
              attr :user.property/related-block
              page-ref [:block/uuid page]
              subject-ref [:block/uuid subject]
              _ (d/transact! conn (create-graph/build-db-initial-data "{}"))
              _ (d/transact! conn [{:block/uuid page :block/name "batch-created property"
                                    :block/title "Batch-created property"}
                                   {:block/uuid subject :block/title "Property owner"
                                    :block/parent page-ref :block/page page-ref :block/order "a0"
                                    :block/created-at 1 :block/updated-at 1}])
              schema (schema-ops (str property)
                                 {:db/ident attr :block/uuid property
                                  :block/name "related block" :block/title "Related block"
                                  :block/tags :logseq.class/Property :logseq.property/type :node
                                  :db/valueType :db.type/ref :db/cardinality :db.cardinality/one
                                  :block/created-at 1 :block/updated-at 1})
              items (vec (concat schema
                                 [[:db/add subject-ref attr (str target)]]
                                 (large-block-insert-tx page 72)
                                 [[:db/add (str target) :block/uuid target]
                                  [:db/add (str target) :block/title "Related target"]
                                  [:db/add (str target) :block/parent page-ref]
                                  [:db/add (str target) :block/page page-ref]
                                  [:db/add (str target) :block/order "z0"]
                                  [:db/add (str target) :block/created-at 1]
                                  [:db/add (str target) :block/updated-at 1]]))
              expected (:db-after (d/with @conn items))
              before (storage/get-t sql)
              entry {:tx-id (random-uuid) :outliner-op :batch-import-edn
                     :tx (protocol/tx->transit items)}
              self #js {:sql sql :conn conn :schema-ready true}
              response (with-redefs [ws/broadcast! (fn [& _] nil)]
                         (sync-handler/handle-tx-batch! self nil [entry] before))]
          (is (= target (-> (d/entity expected subject-ref) attr :block/uuid)))
          (is (= "tx/batch/ok" (:type response)) (pr-str (dissoc response :txs)))
          (is (= target (-> (d/entity @conn subject-ref) attr :block/uuid)))
          (is (= (sync-checksum/recompute-checksum @conn) (storage/get-checksum sql))))))))

(deftest tx-batch-applies-large-entry-with-negative-tempids-in-ordered-chunks-test
  (testing "large tx entries with tempids are still accepted and chunked safely"
    (with-memory-sql
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (storage/open-conn sql)
              page-uuid (random-uuid)
              _ (d/transact! conn [{:block/uuid page-uuid
                                    :block/name "large-tempid-page"
                                    :block/title "large-tempid-page"}])
              t-before (storage/get-t sql)
              tx-data (vec
                       (mapcat (fn [idx]
                                 (let [eid (- -1 idx)]
                                   [[:db/add eid :block/uuid (random-uuid)]
                                    [:db/add eid :block/title (str "large-tempid-block-" idx)]
                                    [:db/add eid :block/page [:block/uuid page-uuid]]
                                    [:db/add eid :block/parent [:block/uuid page-uuid]]
                                    [:db/add eid :block/order "a0"]
                                    [:db/add eid :block/created-at idx]
                                    [:db/add eid :block/updated-at idx]]))
                               (range 300)))
              tx-entry {:tx (protocol/tx->transit tx-data)
                        :tx-id (random-uuid)
                        :outliner-op :insert-blocks}
              self #js {:sql sql
                        :conn conn
                        :schema-ready true}
              tx-report-count (atom 0)
              response (try
                         (d/listen! conn ::large-tempid-entry-chunks
                                    (fn [_tx-report]
                                      (swap! tx-report-count inc)))
                         (with-redefs [ws/broadcast! (fn [& _] nil)]
                           (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))
                         (finally
                           (d/unlisten! conn ::large-tempid-entry-chunks)))]
          (is (= "tx/batch/ok" (:type response)))
          (is (number? (:t-before response)))
          (when (number? (:t-before response))
            (is (= (:txs response)
                   (storage/fetch-tx-since (.-sql self) (:t-before response)))))
          (is (> @tx-report-count 1))
          (is (= (+ t-before @tx-report-count) (:t response)))
          (is (= @tx-report-count (count (storage/fetch-tx-since sql t-before))))
          (is (= 300 (block-title-prefix-count @conn "large-tempid-block-"))))))))

(deftest tx-batch-applies-large-entry-with-dependent-blocks-across-chunks-test
  (testing "large tx chunking preserves ordered parent-before-child dependencies"
    (with-memory-sql
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (storage/open-conn sql)
              page-uuid (random-uuid)
              _ (d/transact! conn [{:block/uuid page-uuid
                                    :block/name "large-dependency-page"
                                    :block/title "large-dependency-page"}])
              t-before (storage/get-t sql)
              parent-uuid (random-uuid)
              child-uuid (random-uuid)
              parent-eid "large-dependency-parent"
              child-eid "large-dependency-child"
              filler-tx (large-block-insert-tx page-uuid 70)
              parent-tx [[:db/add parent-eid :block/uuid parent-uuid]
                         [:db/add parent-eid :block/title "large-dependency-parent"]
                         [:db/add parent-eid :block/page [:block/uuid page-uuid]]
                         [:db/add parent-eid :block/parent [:block/uuid page-uuid]]
                         [:db/add parent-eid :block/order "z0"]
                         [:db/add parent-eid :block/created-at 1]
                         [:db/add parent-eid :block/updated-at 1]]
              child-tx [[:db/add child-eid :block/uuid child-uuid]
                        [:db/add child-eid :block/title "large-dependency-child"]
                        [:db/add child-eid :block/page [:block/uuid page-uuid]]
                        [:db/add child-eid :block/parent [:block/uuid parent-uuid]]
                        [:db/add child-eid :block/order "z1"]
                        [:db/add child-eid :block/created-at 2]
                        [:db/add child-eid :block/updated-at 2]]
              tx-data (vec (concat filler-tx parent-tx child-tx))
              tx-entry {:tx (protocol/tx->transit tx-data)
                        :tx-id (random-uuid)
                        :outliner-op :insert-blocks}
              self #js {:sql sql
                        :conn conn
                        :schema-ready true}
              tx-data-counts (atom [])
              response (try
                         (d/listen! conn ::large-dependent-block-chunks
                                    (fn [{:keys [tx-data]}]
                                      (swap! tx-data-counts conj (count tx-data))))
                         (with-redefs [ws/broadcast! (fn [& _] nil)]
                           (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))
                         (finally
                           (d/unlisten! conn ::large-dependent-block-chunks)))]
          (is (= "tx/batch/ok" (:type response)))
          (is (number? (:t-before response)))
          (when (number? (:t-before response))
            (is (= (:txs response)
                   (storage/fetch-tx-since (.-sql self) (:t-before response)))))
          (is (= [497 7] @tx-data-counts))
          (is (= @tx-data-counts
                 (mapv (comp count protocol/transit->tx :tx)
                       (storage/fetch-tx-since sql t-before))))
          (is (= parent-uuid
                 (get-in (d/pull @conn [{:block/parent [:block/uuid]}]
                                 [:block/uuid child-uuid])
                         [:block/parent :block/uuid])))
          (is (= 70 (block-title-prefix-count @conn "large-op-block-")))
          (is (= 3 (block-title-prefix-count @conn "large-dependency-"))))))))

(deftest tx-batch-keeps-value-replacement-in-one-chunk-test
  (testing "a large tx keeps a cardinality-one retract/add pair in one chunk"
    (with-memory-sql
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (storage/open-conn sql)
              ;; Enable the db-graph transact validation that rejects a block
              ;; left without a required attribute.
              _ (d/transact! conn [{:db/ident :logseq.kv/db-type
                                    :kv/value "db"}])
              page-uuid (random-uuid)
              block-uuid (random-uuid)
              _ (d/transact! conn [{:block/uuid page-uuid
                                    :block/name "replacement-page"
                                    :block/title "replacement-page"}
                                   {:block/uuid block-uuid
                                    :block/title "replacement-block"
                                    :block/page [:block/uuid page-uuid]
                                    :block/parent [:block/uuid page-uuid]
                                    :block/order "a0"
                                    :block/created-at 1
                                    :block/updated-at 1}])
              page-ref [:block/uuid page-uuid]
              block-ref [:block/uuid block-uuid]
              t-before (storage/get-t sql)
              filler (vec
                      (mapcat (fn [idx]
                                (let [eid (str "replacement-filler-" idx)]
                                  [[:db/add eid :block/uuid (random-uuid)]
                                   [:db/add eid :block/title (str "replacement-filler-" idx)]
                                   [:db/add eid :block/page page-ref]
                                   [:db/add eid :block/parent page-ref]
                                   [:db/add eid :block/order "a0"]
                                   [:db/add eid :block/created-at idx]
                                   [:db/add eid :block/updated-at idx]]))
                              (range 72)))
              ;; The :block/updated-at retract and add straddle the chunk
              ;; boundary; split apart, the retract leaves the block without a
              ;; required attribute and the chunk is rejected.
              tx-data (vec (concat [[:db/retract block-ref :block/updated-at 1]]
                                   filler
                                   [[:db/add block-ref :block/updated-at 2]]))
              tx-entry {:tx (protocol/tx->transit tx-data)
                        :tx-id (random-uuid)
                        :outliner-op :save-block}
              self #js {:sql sql
                        :conn conn
                        :schema-ready true}
              tx-report-count (atom 0)
              response (try
                         (d/listen! conn ::replacement-chunks
                                    (fn [_tx-report]
                                      (swap! tx-report-count inc)))
                         (with-redefs [ws/broadcast! (fn [& _] nil)]
                           (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))
                         (finally
                           (d/unlisten! conn ::replacement-chunks)))]
          (is (= "tx/batch/ok" (:type response)))
          (is (number? (:t-before response)))
          (when (number? (:t-before response))
            (is (= (:txs response)
                   (storage/fetch-tx-since (.-sql self) (:t-before response)))))
          (is (= 1 @tx-report-count))
          (is (= 2 (:block/updated-at (d/entity @conn block-ref))))
          (is (= 72 (block-title-prefix-count @conn "replacement-filler-"))))))))

(deftest tx-batch-applies-large-delete-entry-with-descendants-across-chunks-test
  (doseq [outliner-op [:delete-page :delete-blocks :recycle-delete-permanently]]
    (with-memory-sql
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (storage/open-conn sql)
              page-uuid (random-uuid)
              parent-uuid (random-uuid)
              surviving-page-uuid (random-uuid)
              surviving-block-uuid (random-uuid)
              child-count 520
              child-uuids (vec (repeatedly child-count random-uuid))
              _ (d/transact! conn (create-graph/build-db-initial-data "{}"))
              _ (d/transact! conn
                             (vec
                              (concat
                               [{:block/uuid page-uuid
                                 :block/name "large-delete-page"
                                 :block/title "large-delete-page"
                                 :block/tags :logseq.class/Page
                                 :block/created-at 1
                                 :block/updated-at 1}
                                {:block/uuid parent-uuid
                                 :block/title "large-delete-parent"
                                 :block/page [:block/uuid page-uuid]
                                 :block/parent [:block/uuid page-uuid]
                                 :block/order "d0"
                                 :block/created-at 1
                                 :block/updated-at 1}]
                               (map-indexed
                                (fn [idx child-uuid]
                                  {:block/uuid child-uuid
                                   :block/title (str "large-delete-child-" idx)
                                   :block/page [:block/uuid page-uuid]
                                   :block/parent [:block/uuid parent-uuid]
                                   :block/order (str "d" (inc idx))
                                   :block/created-at idx
                                   :block/updated-at idx})
                                child-uuids))))
              ;; An older block can be moved under a more recently created one.
              _ (d/transact! conn [[:db/add [:block/uuid (first child-uuids)]
                                    :block/parent [:block/uuid (peek child-uuids)]]])
              ;; Compare cleanup of references to the subtree with a single transaction.
              _ (d/transact! conn [{:block/uuid surviving-page-uuid
                                    :block/name "surviving-page" :block/title "Surviving page"
                                    :block/tags :logseq.class/Page :block/created-at 1 :block/updated-at 1}
                                   {:db/id [:block/uuid (peek child-uuids)]
                                    :block/title (str "Nested ref ((" (first child-uuids) "))")
                                    :block/refs [[:block/uuid (first child-uuids)]]}
                                   {:block/uuid surviving-block-uuid
                                    :block/title (str "Survives ((" (peek child-uuids) "))")
                                    :block/page [:block/uuid surviving-page-uuid]
                                    :block/parent [:block/uuid surviving-page-uuid]
                                    :block/refs [[:block/uuid (peek child-uuids)]]
                                    :block/order "a0" :block/created-at 1 :block/updated-at 1}])
              _ (when (= :recycle-delete-permanently outliner-op)
                  (d/transact! conn [[:db/add [:block/uuid page-uuid] :logseq.property/deleted-at 1]]))
              t-before (storage/get-t sql)
              before-db @conn
              delete-page? (not= :delete-blocks outliner-op)
              root-ref [:block/uuid (if delete-page? page-uuid parent-uuid)]
              items (if (= :recycle-delete-permanently outliner-op)
                      (let [local-conn (d/conn-from-db before-db)
                            local-items (outliner-recycle/permanently-delete-tx-data before-db (d/entity before-db root-ref))
                            report (ldb/transact! local-conn local-items {:outliner-op outliner-op})]
                        (db-normalize/normalize-tx-data (:db-after report) before-db (:tx-data report)))
                      [[:db/retractEntity root-ref]])
              tx-entry {:tx (protocol/tx->transit (vec items))
                        :tx-id (random-uuid)
                        :outliner-op outliner-op}
              atomic (d/conn-from-db before-db)
              all-deletes (mapv #(vector :db/retractEntity [:block/uuid %])
                                (cond-> (conj child-uuids parent-uuid) delete-page? (conj page-uuid)))
              _ (ldb/transact! atomic all-deletes {:outliner-op outliner-op})
              self #js {:sql sql
                        :conn conn
                        :schema-ready true}
              tx-report-count (atom 0)
              response (try
                         (d/listen! conn ::large-delete-block-chunks
                                    (fn [_tx-report]
                                      (swap! tx-report-count inc)))
                         (with-redefs [ws/broadcast! (fn [& _] nil)]
                           (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))
                         (finally
                           (d/unlisten! conn ::large-delete-block-chunks)))]
          (is (= "tx/batch/ok" (:type response)) (pr-str (dissoc response :txs)))
          (is (number? (:t-before response)))
          (when (number? (:t-before response))
            (is (= (:txs response)
                   (storage/fetch-tx-since (.-sql self) (:t-before response)))))
          (is (> @tx-report-count 1))
          (is (> (:t response) t-before))
          (is (pos? (count (storage/fetch-tx-since sql t-before))))
          (is (= (not delete-page?) (some? (d/entity @conn [:block/uuid page-uuid]))))
          (is (nil? (d/entity @conn [:block/uuid parent-uuid])))
          (is (every? nil? (map #(d/entity @conn [:block/uuid %]) child-uuids)))
          (is (zero? (block-title-prefix-count @conn "large-delete-child-")))
          (let [rows (storage/fetch-tx-since sql t-before)
                replicas (reductions (fn [db row]
                                       (:db-after (d/with db (protocol/transit->tx (:tx row)))))
                                     before-db rows)]
            (doseq [db (rest replicas)]
              (is (every? (fn [uuid]
                            (if-let [block (d/entity db [:block/uuid uuid])]
                              (and (:block/parent block) (:block/page block))
                              true))
                          (conj child-uuids parent-uuid))))
            (is (= (:checksum response)
                   (sync-checksum/recompute-checksum @conn)
                   (sync-checksum/recompute-checksum (last replicas))
                   (sync-checksum/recompute-checksum @atomic)))))))))

(deftest tx-batch-keeps-page-fixups-with-a-move-out-of-a-deleted-page-test
  (doseq [outliner-op [:delete-page :delete-blocks]]
    (with-memory-sql
      (fn [sql]
        (let [conn (storage/open-conn sql)
              [source destination child descendant] (repeatedly 4 random-uuid)
              source-ref [:block/uuid source]
              destination-ref [:block/uuid destination]
              child-ref [:block/uuid child]
              page (fn [uuid title]
                     {:block/uuid uuid :block/name (string/lower-case title) :block/title title
                      :block/tags :logseq.class/Page :block/created-at 1 :block/updated-at 1})
              block (fn [uuid title parent order]
                      {:block/uuid uuid :block/title title :block/page source-ref
                       :block/parent parent :block/order order :block/created-at 1 :block/updated-at 1})
              _ (d/transact! conn (create-graph/build-db-initial-data "{}"))
              _ (d/transact! conn [(page source "Source")
                                   (page destination "Destination")
                                   (block child "Moved child" source-ref "a0")
                                   (block descendant "Moved descendant" child-ref "a1")])
              before (storage/get-t sql)
              before-db @conn
              items (into [[:db/retractEntity source-ref]
                           [:db/add child-ref :block/parent destination-ref]]
                          (large-block-insert-tx destination 72))
              entry {:tx-id (random-uuid) :outliner-op outliner-op :tx (protocol/tx->transit items)}
              self #js {:sql sql :conn conn :schema-ready true}
              result (with-redefs [ws/broadcast! (fn [& _] nil)]
                       (sync-handler/handle-tx-batch! self nil [entry] before))]
          (is (= "tx/batch/ok" (:type result)) (pr-str (dissoc result :txs)))
          (is (nil? (d/entity @conn source-ref)))
          (is (= destination (-> (d/entity @conn child-ref) :block/parent :block/uuid)))
          (doseq [uuid [child descendant]]
            (is (= destination (-> (d/entity @conn [:block/uuid uuid]) :block/page :block/uuid))))
          (let [replica (reduce (fn [db row]
                                  (:db-after (d/with db (protocol/transit->tx (:tx row)))))
                                before-db
                                (storage/fetch-tx-since sql before))]
            (is (= (:checksum result)
                   (sync-checksum/recompute-checksum @conn)
                   (sync-checksum/recompute-checksum replica)))))))))

(deftest tx-batch-rolls-back-large-entry-when-live-chunk-fails-test
  (testing "large tx live chunk failure leaves no persisted partial chunks"
    (with-memory-sql
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (storage/open-conn sql)
              page-uuid (random-uuid)
              _ (d/transact! conn [{:block/uuid page-uuid
                                    :block/name "large-rollback-page"
                                    :block/title "large-rollback-page"}])
              t-before (storage/get-t sql)
              checksum-before (storage/get-checksum sql)
              missing-parent-uuid (random-uuid)
              tx-data* (large-block-insert-tx page-uuid 1200)
              [_op entity _attr _value tx] (nth tx-data* 150)
              tx-data (assoc tx-data*
                             150 [:db/add entity :block/page [:block/uuid missing-parent-uuid] tx])
              tx-entry {:tx (protocol/tx->transit tx-data)
                        :tx-id (random-uuid)
                        :outliner-op :insert-blocks}
              self #js {:sql sql
                        :conn conn
                        :schema-ready true}
              response (with-redefs [ws/broadcast! (fn [& _] nil)]
                         (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))]
          (is (= "tx/reject" (:type response)))
          (is (= "db transact failed" (:reason response)))
          (is (= t-before (storage/get-t sql)))
          (is (= checksum-before (storage/get-checksum sql)))
          (is (empty? (storage/fetch-tx-since sql t-before)))
          (is (zero? (block-title-prefix-count @(.-conn self) "large-op-block-"))))))))

(deftest tx-batch-rolls-back-large-entry-when-later-live-chunk-fails-test
  (testing "large tx later chunk failure leaves no persisted partial chunks"
    (with-memory-sql
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (storage/open-conn sql)
              page-uuid (random-uuid)
              _ (d/transact! conn [{:block/uuid page-uuid
                                    :block/name "large-later-rollback-page"
                                    :block/title "large-later-rollback-page"}])
              t-before (storage/get-t sql)
              checksum-before (storage/get-checksum sql)
              missing-parent-uuid (random-uuid)
              tx-data* (large-block-insert-tx page-uuid 1200)
              [_op entity _attr _value tx] (nth tx-data* 700)
              tx-data (assoc tx-data*
                             700 [:db/add entity :block/page [:block/uuid missing-parent-uuid] tx])
              tx-entry {:tx (protocol/tx->transit tx-data)
                        :tx-id (random-uuid)
                        :outliner-op :insert-blocks}
              self #js {:sql sql
                        :conn conn
                        :schema-ready true}
              response (with-redefs [ws/broadcast! (fn [& _] nil)]
                         (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))]
          (is (= "tx/reject" (:type response)))
          (is (= "db transact failed" (:reason response)))
          (is (= t-before (storage/get-t sql)))
          (is (= checksum-before (storage/get-checksum sql)))
          (is (empty? (storage/fetch-tx-since sql t-before)))
          (is (zero? (block-title-prefix-count @(.-conn self) "large-op-block-"))))))))

(deftest tx-batch-large-entry-uses-bounded-visible-tx-reports-test
  (testing "large tx chunks are visible and each tx report stays bounded"
    (with-memory-sql
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (storage/open-conn sql)
              page-uuid (random-uuid)
              _ (d/transact! conn [{:block/uuid page-uuid
                                    :block/name "large-validation-page"
                                    :block/title "large-validation-page"}])
              t-before (storage/get-t sql)
              block-count 1200
              tx-data (large-block-insert-tx page-uuid block-count)
              tx-entry {:tx (protocol/tx->transit tx-data)
                        :tx-id (random-uuid)
                        :outliner-op :insert-blocks}
              self #js {:sql sql
                        :conn conn
                        :schema-ready true}
              tx-data-counts (atom [])
              response (try
                         (d/listen! conn ::large-visible-tx-report-size
                                    (fn [{:keys [tx-data]}]
                                      (swap! tx-data-counts conj (count tx-data))))
                         (with-redefs [ws/broadcast! (fn [& _] nil)]
                           (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))
                         (finally
                           (d/unlisten! conn ::large-visible-tx-report-size)))]
          (is (= "tx/batch/ok" (:type response)))
          (is (number? (:t-before response)))
          (when (number? (:t-before response))
            (is (= (:txs response)
                   (storage/fetch-tx-since (.-sql self) (:t-before response)))))
          (is (= (count tx-data) (reduce + @tx-data-counts)))
          (is (every? #(<= % 500) @tx-data-counts)))))))

(deftest tx-batch-large-entry-checksum-matches-each-journal-prefix-test
  (testing "the checksum at each staged journal position matches its graph state"
    (with-memory-sql
      (fn [sql]
        (storage/init-schema! sql)
        (let [conn (storage/open-conn sql)
              page-uuid (random-uuid)
              _ (d/transact! conn [{:block/uuid page-uuid
                                    :block/name "large-checksum-page"
                                    :block/title "large-checksum-page"}])
              t-before (storage/get-t sql)
              block-count 1200
              tx-data (large-block-insert-tx page-uuid block-count)
              tx-entry {:tx (protocol/tx->transit tx-data)
                        :tx-id (random-uuid)
                        :outliner-op :insert-blocks}
              self #js {:sql sql
                        :conn conn
                        :schema-ready true}
              original-set-checksum! storage/set-checksum!
              checksum-updates (atom [])
              response (with-redefs [storage/set-checksum! (fn [sql* checksum]
                                                             (swap! checksum-updates conj
                                                                    [(storage/get-t sql*) checksum
                                                                     (sync-checksum/recompute-checksum @conn)])
                                                             (original-set-checksum! sql* checksum))
                                     ws/broadcast! (fn [& _] nil)]
                         (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))]
          (is (= "tx/batch/ok" (:type response)))
          (is (number? (:t-before response)))
          (when (number? (:t-before response))
            (is (= (:txs response)
                   (storage/fetch-tx-since (.-sql self) (:t-before response)))))
          (is (> (:t response) (inc t-before)))
          (is (= (range (inc t-before) (inc (:t response)))
                 (map first @checksum-updates)))
          (is (every? (fn [[_t stored recomputed]] (= stored recomputed)) @checksum-updates))
          (is (= (sync-checksum/recompute-checksum @(storage/open-conn sql))
                 (storage/get-checksum sql)
                 (:checksum response))))))))

(deftest inline-title-replacement-removes-the-superseded-object-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            self #js {:sql sql :conn conn :schema-ready true
                      :state #js {:getWebSockets (fn [] #js [])}}
            u (random-uuid)
            ref [:block/uuid u]]
        (d/transact! conn [{:block/uuid u :block/name "page" :block/title ""
                            :logseq.property.sync/large-title-object
                            {:asset-uuid "previous-title" :asset-type "txt"}}])
        (let [response (sync-handler/handle-tx-batch! self nil
                         [{:tx-id (random-uuid) :tx (protocol/tx->transit [[:db/add ref :block/title ""]])}]
                         (storage/get-t sql))]
          (is (= "tx/batch/ok" (:type response)))
          (is (nil? (:logseq.property.sync/large-title-object (d/entity @conn ref))))
          (is (= "" (:block/title (d/entity @conn ref)))))))))

(deftest finished-snapshot-upload-persists-provided-checksum-test
  (async done
         (-> (with-memory-sql-async
              (fn [sql]
                (let [conn (storage/open-conn sql)
                      checksum (sync-checksum/recompute-checksum @conn)
                      self #js {:sql sql :conn conn :schema-ready true}
                      request (js/Request. (str "http://localhost/sync/graph-1/snapshot/upload?reset=false&finished=true&checksum=" checksum)
                                           #js {:method "POST" :body (js/Uint8Array. 0)})]
                  (d/store @conn)
                  (storage/set-meta! sql :snapshot-uploading? true)
                  (is (nil? (storage/get-checksum sql)))
                  (p/with-redefs [sync-handler/<set-graph-ready-for-use!
                                  (fn [_self _graph-id _graph-ready-for-use?] (p/resolved true))]
                    (p/let [response (sync-handler/handle-http self request)
                            body (json-body response)]
                      (is (= 200 (.-status response)))
                      (is (= {:ok true :count 0} body))
                      (is (= checksum (storage/get-checksum sql))))))))
             (p/catch (fn [error] (is false (str error))))
             (p/finally done))))

(deftest snapshot-upload-returns-413-when-sqlite-row-is-too-large-test
  (async done
         (let [sql (test-sql/make-sql)
               conn (d/create-conn db-schema/schema)
               self #js {:sql sql
                         :conn conn
                         :schema-ready true
                         :env #js {"DB" nil}}
               request (js/Request. "http://localhost/sync/graph-1/snapshot/upload?graph-id=graph-1&finished=true"
                                    #js {:method "POST"
                                         :body (js/Uint8Array. 0)})]
           (-> (p/with-redefs [sync-handler/import-snapshot-stream! (fn [_self _stream _reset?]
                                                                      (p/rejected (js/Error. "string or blob too big: SQLITE_TOOBIG")))
                               sync-handler/<set-graph-ready-for-use! (fn [_self _graph-id _graph-ready-for-use?]
                                                                        (p/resolved true))]
                 (p/let [resp (sync-handler/handle {:self self
                                                    :request request
                                                    :url (js/URL. (.-url request))
                                                    :route {:handler :sync/snapshot-upload}})
                         text (.text resp)
                         body (js->clj (js/JSON.parse text) :keywordize-keys true)]
                   (is (= 413 (.-status resp)))
                   (is (= {:error "snapshot row too large"} body))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest snapshot-retry-rejects-rows-and-finalization-from-the-previous-attempt-test
  (async done
    (-> (with-memory-sql-async
         (fn [sql]
           (let [self #js {:sql sql}
                 [rows checksum] (test-snapshot)
                 first-receipt (str (random-uuid))
                 retry-receipt (str (random-uuid))
                 upload (fn [parts batch]
                          (sync-handler/handle-http
                           self
                           (js/Request. (str "http://localhost/sync/graph-1/snapshot/upload?" parts)
                                        #js {:method "POST"
                                             :body (#'sync-handler/frame-bytes
                                                    (snapshot/encode-rows batch))})))
                 start (fn [n id batch]
                         (upload (str "reset=true&finished=false&attempt=" n "&receipt=" id) batch))
                 finish (fn [id] (upload (str "reset=false&finished=true&checksum=" checksum "&receipt=" id) []))]
             (p/with-redefs [sync-handler/<set-graph-ready-for-use! (fn [& _] (p/resolved true))]
               (p/let [first-response (start 1 first-receipt [[99 "old row" nil]])
                       retry-response (start 2 retry-receipt rows)
                       stale-reset (start 1 first-receipt [[99 "old reset" nil]])
                       stale-rows (upload (str "reset=false&finished=false&receipt=" first-receipt)
                                          [[99 "late row" nil]])
                       stale-final (finish first-receipt)
                       legacy-reset (upload "reset=true&finished=false" [])
                       final-response (finish retry-receipt)]
                 (is (= [200 200 409 409 409 409 200]
                        (mapv #(.-status %) [first-response retry-response stale-reset stale-rows stale-final
                                            legacy-reset final-response])))
                 (is (empty? (common/get-sql-rows (common/sql-exec sql "select addr from kvs where addr = ?" 99))))
                 (is (= checksum (storage/get-checksum sql)
                        (sync-checksum/recompute-checksum @(storage/open-conn sql)))))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(deftest import-snapshot-stream-reads-the-visible-bytes-of-each-chunk-test
  (async done
         (let [rows [[42 "payload" nil] [43 "fragmented" nil]]
               frame (#'sync-handler/frame-bytes (snapshot/encode-rows [(first rows)]))
               second-frame (#'sync-handler/frame-bytes (snapshot/encode-rows [(second rows)]))
               backing (js/Uint8Array. (+ 11 (.-byteLength frame)))
               _ (.setUint32 (js/DataView. (.-buffer backing)) 0 1 false)
               _ (.set backing frame 11)
               chunks (volatile! [(.subarray backing 11)
                                  (.subarray second-frame 0 2)
                                  (.subarray second-frame 2 8)
                                  (.subarray second-frame 8)])
               reader #js {:read (fn []
                                   (p/resolved (if-let [chunk (first @chunks)]
                                                 (do (vswap! chunks next)
                                                     #js {:done false :value chunk})
                                                 #js {:done true})))
                           :releaseLock (fn [])}
               stream #js {:getReader (constantly reader)}]
           (-> (with-memory-sql-async
                 (fn [sql]
                   (storage/init-schema! sql)
                   (p/let [count (#'sync-handler/import-snapshot-stream! sql stream)]
                     (is (= 2 count))
                     (is (= rows (storage/snapshot-node-page sql [42 43] 1024))))))
               (p/catch (fn [error] (is false (str error))))
               (p/finally done)))))

(deftest snapshot-upload-rejects-oversized-frame-with-only-its-header-test
  (async done
         (let [header (js/Uint8Array. 4)
               _ (.setUint32 (js/DataView. (.-buffer header)) 0 1000000 false)
               request (js/Request. "http://localhost/snapshot/upload?graph-id=fixture&reset=false"
                                    #js {:method "POST" :body header})]
           (-> (with-memory-sql-async
                 (fn [sql]
                   (storage/init-schema! sql)
                   (storage/set-meta! sql :snapshot-uploading? true)
                   (p/let [response (sync-handler/handle-http #js {:sql sql :schema-ready true} request)
                           result (.json response)]
                     (is (= 413 (.-status response)))
                     (is (= "snapshot frame too large" (aget result "error"))))))
               (p/catch (fn [error] (is false (str error))))
               (p/finally done)))))

(deftest tx-batch-rejects-when-a-tx-entry-fails-test
  (testing "db transact failure rejects the batch"
    (let [sql (test-sql/make-sql)
          conn (d/create-conn db-schema/schema)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          tx-entry-1 {:tx (protocol/tx->transit [[:db/add -1 :block/title "ok"]])
                      :outliner-op :save-block}
          tx-entry-2 {:tx (protocol/tx->transit [[:db/add -2 :block/title "bad"]])
                      :outliner-op :save-block}
          apply-calls (atom 0)
          apply-tx-entry (fn [_conn tx-entry]
                           (swap! apply-calls inc)
                           (when (= 2 @apply-calls)
                             (throw (ex-info "DB write failed with invalid data"
                                             {:tx-entry tx-entry}))))
          response (with-redefs [ws/broadcast! (fn [& _] nil)
                                 sync-handler/apply-tx-entry! (fn
                                                                ([conn tx-entry]
                                                                 (apply-tx-entry conn tx-entry))
                                                                ([_self conn tx-entry _request-context]
                                                                 (apply-tx-entry conn tx-entry)))]
                     (sync-handler/handle-tx-batch! self nil [tx-entry-1 tx-entry-2] 0))]
      (is (= "tx/reject" (:type response)))
      (is (= "db transact failed" (:reason response)))
      (is (= 0 (:t response)))
      (is (nil? (:data response)))
      (is (= 2 @apply-calls)))))

(deftest tx-batch-reject-includes-success-and-failed-tx-ids-test
  (testing "partial failure returns success and failed tx ids and broadcasts changed once"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          success-tx-id (random-uuid)
          failed-tx-id (random-uuid)
          success-block-uuid (random-uuid)
          missing-uuid (random-uuid)
          tx-entry-1 {:tx-id success-tx-id
                      :tx (protocol/tx->transit [{:db/id -1
                                                  :block/uuid success-block-uuid
                                                  :block/title "ok"}])
                      :outliner-op :save-block}
          tx-entry-2 {:tx-id failed-tx-id
                      :tx (protocol/tx->transit [[:db/add [:block/uuid missing-uuid] :block/title "stale" 1]])
                      :outliner-op :save-block}
          changed-messages (atom [])
          response (with-redefs [ws/broadcast! (fn [_self _sender payload]
                                                 (swap! changed-messages conj payload))]
                     (sync-handler/handle-tx-batch! self nil [tx-entry-1 tx-entry-2] 0))]
      (is (= "tx/reject" (:type response)))
      (is (= "db transact failed" (:reason response)))
      (is (= 1 (:t response)))
      (is (= [success-tx-id] (:success-tx-ids response)))
      (is (= failed-tx-id (:failed-tx-id response)))
      (is (= [{:type "changed" :t 1}] @changed-messages))
      (is (some? (d/entity @conn [:block/uuid success-block-uuid])))
      (is (nil? (d/entity @conn [:block/uuid missing-uuid]))))))

(deftest tx-batch-accepts-stale-delete-as-idempotent-test
  (doseq [outliner-op [:delete-blocks :delete-page]]
    (testing (str outliner-op " succeeds when the target is already absent")
      (let [sql (test-sql/make-sql)
            conn (storage/open-conn sql)
            self #js {:sql sql
                      :conn conn
                      :schema-ready true}
            stale-delete-tx-id (random-uuid)
            missing-delete-uuid (random-uuid)
            t-before (storage/get-t sql)
            checksum-before (sync-checksum/recompute-checksum @conn)
            stale-delete-entry {:tx-id stale-delete-tx-id
                                :tx (protocol/tx->transit
                                     [[:db/retractEntity [:block/uuid missing-delete-uuid]]])
                                :outliner-op outliner-op}
            changed-messages (atom [])
            response (with-redefs [ws/broadcast! (fn [_self _sender payload]
                                                   (swap! changed-messages conj payload))]
                       (sync-handler/handle-tx-batch! self nil [stale-delete-entry] t-before))]
        (is (= "tx/batch/ok" (:type response)))
        (is (number? (:t-before response)))
        (when (number? (:t-before response))
          (is (= (:txs response)
                 (storage/fetch-tx-since (.-sql self) (:t-before response)))))
        (is (= (inc t-before) (:t response)))
        (is (= checksum-before (:checksum response)))
        (is (= [(inc t-before)] (mapv :t @changed-messages)))))))

(deftest tx-batch-rejects-empty-delete-input-test
  (testing "an originally empty delete remains invalid"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          empty-delete-tx-id (random-uuid)
          t-before (storage/get-t sql)
          empty-delete-entry {:tx-id empty-delete-tx-id
                              :tx (protocol/tx->transit [])
                              :outliner-op :delete-blocks}
          response (sync-handler/handle-tx-batch! self nil [empty-delete-entry] t-before)]
      (is (= "tx/reject" (:type response)))
      (is (= "db transact failed" (:reason response)))
      (is (= empty-delete-tx-id (:failed-tx-id response))))))

(deftest tx-batch-reports-stale-delete-success-before-later-failure-test
  (testing "an idempotent delete is acknowledged before a later tx fails"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          stale-delete-tx-id (random-uuid)
          later-failed-tx-id (random-uuid)
          missing-delete-uuid (random-uuid)
          missing-update-uuid (random-uuid)
          t-before (storage/get-t sql)
          stale-delete-entry {:tx-id stale-delete-tx-id
                              :tx (protocol/tx->transit
                                   [[:db/retractEntity [:block/uuid missing-delete-uuid]]])
                              :outliner-op :delete-blocks}
          later-failed-entry {:tx-id later-failed-tx-id
                              :tx (protocol/tx->transit
                                   [[:db/add [:block/uuid missing-update-uuid] :block/title "stale" 1]])
                              :outliner-op :save-block}
          changed-messages (atom [])
          response (with-redefs [ws/broadcast! (fn [_self _sender payload]
                                                 (swap! changed-messages conj payload))]
                     (sync-handler/handle-tx-batch! self nil [stale-delete-entry later-failed-entry] t-before))]
      (is (= "tx/reject" (:type response)))
      (is (= "db transact failed" (:reason response)))
      (is (= (inc t-before) (:t response)))
      (is (= later-failed-tx-id (:failed-tx-id response)))
      (is (= [stale-delete-tx-id] (:success-tx-ids response)))
      (is (= [(inc t-before)] (mapv :t @changed-messages))))))

(deftest tx-batch-ignores-empty-rebase-entry-test
  (testing "empty rebase entry is a no-op: no t increment, no tx-log append, no changed broadcast"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          t-before (storage/get-t sql)
          tx-entry {:tx (protocol/tx->transit [])
                    :outliner-op :rebase}
          changed-messages (atom [])
          response (with-redefs [ws/broadcast! (fn [_self _sender payload]
                                                 (swap! changed-messages conj payload))]
                     (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (= t-before (:t response)))
      (is (empty? (storage/fetch-tx-since sql t-before)))
      (is (empty? @changed-messages)))))

(deftest tx-batch-mixed-empty-rebase-and-real-entry-test
  (testing "empty rebase entry is ignored while real tx still applies"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          t-before (storage/get-t sql)
          noop-rebase-entry {:tx (protocol/tx->transit [])
                             :outliner-op :rebase}
          block-uuid (random-uuid)
          real-entry {:tx (protocol/tx->transit [[:db/add -1 :block/uuid block-uuid]
                                                 [:db/add -1 :block/title "applied"]])
                      :outliner-op :save-block}
          changed-messages (atom [])
          response (with-redefs [ws/broadcast! (fn [_self _sender payload]
                                                 (swap! changed-messages conj payload))]
                     (sync-handler/handle-tx-batch! self nil [noop-rebase-entry real-entry] t-before))
          txs (storage/fetch-tx-since sql t-before)]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (= (inc t-before) (:t response)))
      (is (= 1 (count txs)))
      (is (= :save-block (:outliner-op (first txs))))
      (is (= [{:type "changed" :t (inc t-before)}] @changed-messages)))))

(deftest failed-reload-aborts-stale-rebase-and-rest-of-batch
  (with-memory-sql
    (fn [sql]
      (let [self #js {:sql sql :conn (storage/open-conn sql) :schema-ready true}
            stale {:tx-id (random-uuid)
                   :outliner-op :rebase
                   :tx (protocol/tx->transit [[:db/add [:block/uuid (random-uuid)] :block/title "stale"]])}
            later {:tx-id (random-uuid)
                   :outliner-op :save-block
                   :tx (protocol/tx->transit [{:block/uuid (random-uuid) :block/title "later"}])}
            response (with-redefs [ldb/reload-conn-from-storage! (fn [_] (throw (js/Error. "Reload failed")))
                                   ws/broadcast! (fn [& _] nil)]
                       (sync-handler/handle-tx-batch! self nil [stale later] 0))]
        (is (= "tx/reject" (:type response)))
        (is (= (:tx-id stale) (:failed-tx-id response)))
        (is (zero? (storage/get-t sql)))
        (is (empty? (storage/fetch-tx-since sql 0)))))))

(deftest tx-batch-ignores-stale-rebase-with-missing-lookup-entity-test
  (testing "stale rebase lookup refs to missing entities are treated as no-op"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          page-uuid (random-uuid)
          parent-uuid (random-uuid)
          missing-block-uuid (random-uuid)
          _ (d/transact! conn [{:block/uuid page-uuid
                                :block/name "rebase-stale-page"
                                :block/title "rebase-stale-page"}
                               {:block/uuid parent-uuid
                                :block/title "existing-parent"
                                :block/order "a0"
                                :block/parent [:block/uuid page-uuid]
                                :block/page [:block/uuid page-uuid]}])
          t-before (storage/get-t sql)
          checksum-before (storage/get-checksum sql)
          tx-entry {:tx (protocol/tx->transit
                         [[:db/retract [:block/uuid missing-block-uuid]
                           :block/parent
                           [:block/uuid page-uuid]
                           536882158]
                          [:db/add [:block/uuid missing-block-uuid]
                           :block/parent
                           [:block/uuid parent-uuid]
                           536882158]
                          [:db/retract [:block/uuid missing-block-uuid]
                           :block/order
                           "a100001V"
                           536882158]
                          [:db/add [:block/uuid missing-block-uuid]
                           :block/order
                           "a0"
                           536882158]])
                    :outliner-op :rebase}
          changed-messages (atom [])
          response (with-redefs [ws/broadcast! (fn [_self _sender payload]
                                                 (swap! changed-messages conj payload))]
                     (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (= t-before (:t response)))
      (is (= checksum-before (storage/get-checksum sql)))
      (is (empty? (storage/fetch-tx-since sql t-before)))
      (is (empty? @changed-messages)))))

(deftest tx-batch-acknowledges-noop-stale-rebase-with-tx-id-test
  (testing "an accepted no-op should acknowledge its client tx id"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          tx-id (random-uuid)
          page-uuid (random-uuid)
          parent-uuid (random-uuid)
          missing-block-uuid (random-uuid)
          _ (d/transact! conn [{:block/uuid page-uuid
                                :block/name "rebase-stale-page-with-tx-id"
                                :block/title "rebase-stale-page-with-tx-id"}
                               {:block/uuid parent-uuid
                                :block/title "existing-parent"
                                :block/order "a0"
                                :block/parent [:block/uuid page-uuid]
                                :block/page [:block/uuid page-uuid]}])
          t-before (storage/get-t sql)
          checksum-before (storage/get-checksum sql)
          tx-entry {:tx-id tx-id
                    :tx (protocol/tx->transit
                         [[:db/retract [:block/uuid missing-block-uuid]
                           :block/parent
                           [:block/uuid page-uuid]
                           536882158]
                          [:db/add [:block/uuid missing-block-uuid]
                           :block/parent
                           [:block/uuid parent-uuid]
                           536882158]])
                    :outliner-op :rebase}
          changed-messages (atom [])
          response (with-redefs [ws/broadcast! (fn [_self _sender payload]
                                                 (swap! changed-messages conj payload))]
                     (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (= (inc t-before) (:t response)))
      (is (nil? (:failed-tx-id response)))
      (is (= checksum-before (storage/get-checksum sql)))
      (is (= [{:t (inc t-before) :tx (protocol/tx->transit []) :outliner-op :rebase :tx-id tx-id}]
             (storage/fetch-tx-since sql t-before)))
      (is (= [(inc t-before)] (mapv :t @changed-messages))))))

(deftest tx-batch-ignores-stale-fix-with-missing-lookup-entity-test
  (testing "stale fix lookup refs to missing entities are treated as no-op"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          page-uuid (random-uuid)
          sibling-uuid (random-uuid)
          missing-block-uuid (random-uuid)
          _ (d/transact! conn [{:block/uuid page-uuid
                                :block/name "fix-stale-page"
                                :block/title "fix-stale-page"}
                               {:block/uuid sibling-uuid
                                :block/title "existing-sibling"
                                :block/order "a5Uzl"
                                :block/parent [:block/uuid page-uuid]
                                :block/page [:block/uuid page-uuid]}])
          t-before (storage/get-t sql)
          checksum-before (storage/get-checksum sql)
          tx-entry {:tx (protocol/tx->transit
                         [[:db/retract [:block/uuid missing-block-uuid]
                           :block/order
                           "a5Uzl"
                           536871101]
                          [:db/add [:block/uuid missing-block-uuid]
                           :block/order
                           "a5c"
                           536871101]
                          [:db/retract [:block/uuid sibling-uuid]
                           :block/order
                           "a5Uzl"
                           536871101]
                          [:db/add [:block/uuid sibling-uuid]
                           :block/order
                           "a5k"
                           536871101]])
                    :outliner-op :fix}
          changed-messages (atom [])
          response (with-redefs [ws/broadcast! (fn [_self _sender payload]
                                                 (swap! changed-messages conj payload))]
                     (sync-handler/handle-tx-batch! self nil [tx-entry] t-before))]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (= t-before (:t response)))
      (is (= checksum-before (storage/get-checksum sql)))
      (is (empty? (storage/fetch-tx-since sql t-before)))
      (is (empty? @changed-messages)))))

(deftest server-incremental-checksum-matches-full-recompute-fuzz-test
  (testing "server stored checksum stays equal to full recompute across randomized tx/rebase/no-op sequences"
    (doseq [seed (range 1 11)]
      (let [sql (test-sql/make-sql)
            conn (storage/open-conn sql)
            self #js {:sql sql
                      :conn conn
                      :schema-ready true}
            page-uuid (random-uuid)
            root-block-uuid (random-uuid)
            _ (d/transact! conn [{:block/uuid page-uuid
                                  :block/name (str "server-fuzz-page-" seed)
                                  :block/title (str "server-fuzz-page-" seed)}
                                 {:block/uuid root-block-uuid
                                  :block/title (str "server-fuzz-root-" seed)
                                  :block/order "a0"
                                  :block/parent [:block/uuid page-uuid]
                                  :block/page [:block/uuid page-uuid]}])
            rng (seeded-rng seed)]
        (loop [step 0
               prev-t (storage/get-t sql)
               prev-checksum (storage/get-checksum sql)]
          (when (< step 60)
            (let [entry (gen-server-tx-entry rng @conn step)
                  response (with-redefs [ws/broadcast! (fn [& _] nil)]
                             (sync-handler/handle-tx-batch! self nil [entry] prev-t))
                  new-t (:t response)
                  stored-checksum (storage/get-checksum sql)
                  recomputed-checksum (sync-checksum/recompute-checksum @conn)]
              (is (= "tx/batch/ok" (:type response))
                  (str "expected tx/batch/ok at seed " seed " step " step))
              (is (= new-t (storage/get-t sql))
                  (str "t mismatch at seed " seed " step " step))
              (if (> new-t prev-t)
                (do
                  (is (string? stored-checksum)
                      (str "stored checksum missing after mutation at seed " seed " step " step))
                  (is (= recomputed-checksum stored-checksum)
                      (str "checksum mismatch at seed " seed " step " step
                           " recomputed=" recomputed-checksum
                           " stored=" stored-checksum)))
                (is (= prev-checksum stored-checksum)
                    (str "checksum changed on no-op batch at seed " seed " step " step)))
              (recur (inc step) new-t stored-checksum))))))))

(deftest server-checksum-is-invariant-across-commuting-batch-order-test
  (testing "server checksum converges when commuting tx entries are applied in opposite order"
    (let [page-uuid (random-uuid)
          block-a-uuid (random-uuid)
          block-b-uuid (random-uuid)
          seed-db! (fn [conn]
                     (d/transact! conn [{:block/uuid page-uuid
                                         :block/name "server-order-page"
                                         :block/title "server-order-page"}
                                        {:block/uuid block-a-uuid
                                         :block/title "A0"
                                         :block/order "a0"
                                         :block/page [:block/uuid page-uuid]
                                         :block/parent [:block/uuid page-uuid]}
                                        {:block/uuid block-b-uuid
                                         :block/title "B0"
                                         :block/order "a1"
                                         :block/page [:block/uuid page-uuid]
                                         :block/parent [:block/uuid page-uuid]}]))
          entry-a {:tx (protocol/tx->transit [[:db/add [:block/uuid block-a-uuid]
                                               :block/title
                                               "A1"]])
                   :outliner-op :save-block}
          entry-b {:tx (protocol/tx->transit [[:db/add [:block/uuid block-b-uuid]
                                               :block/order
                                               "a9"]])
                   :outliner-op :save-block}
          {:keys [self conn sql]} (make-server-self)
          _ (seed-db! conn)
          _ (apply-entries! self [entry-a entry-b])
          checksum-ab (storage/get-checksum sql)
          recompute-ab (sync-checksum/recompute-checksum @conn)
          pull-ab [(d/pull @conn [:block/title :block/order] [:block/uuid block-a-uuid])
                   (d/pull @conn [:block/title :block/order] [:block/uuid block-b-uuid])]
          {:keys [self conn sql]} (make-server-self)
          _ (seed-db! conn)
          _ (apply-entries! self [entry-b entry-a])
          checksum-ba (storage/get-checksum sql)
          recompute-ba (sync-checksum/recompute-checksum @conn)
          pull-ba [(d/pull @conn [:block/title :block/order] [:block/uuid block-a-uuid])
                   (d/pull @conn [:block/title :block/order] [:block/uuid block-b-uuid])]]
      (is (= recompute-ab checksum-ab))
      (is (= recompute-ba checksum-ba))
      (is (= checksum-ab checksum-ba))
      (is (= pull-ab pull-ba)))))

(deftest server-checksum-is-invariant-across-tx-partitioning-test
  (testing "server checksum converges when identical tx-data is sent as one entry or split entries"
    (let [page-uuid (random-uuid)
          block-a-uuid (random-uuid)
          block-b-uuid (random-uuid)
          seed-db! (fn [conn]
                     (d/transact! conn [{:block/uuid page-uuid
                                         :block/name "server-partition-page"
                                         :block/title "server-partition-page"}
                                        {:block/uuid block-a-uuid
                                         :block/title "A0"
                                         :block/order "a0"
                                         :block/page [:block/uuid page-uuid]
                                         :block/parent [:block/uuid page-uuid]}
                                        {:block/uuid block-b-uuid
                                         :block/title "B0"
                                         :block/order "a1"
                                         :block/page [:block/uuid page-uuid]
                                         :block/parent [:block/uuid page-uuid]}]))
          datom-a [:db/add [:block/uuid block-a-uuid] :block/title "A2"]
          datom-b [:db/add [:block/uuid block-b-uuid] :block/order "a8"]
          one-entry {:tx (protocol/tx->transit [datom-a datom-b])
                     :outliner-op :save-block}
          split-entry-a {:tx (protocol/tx->transit [datom-a])
                         :outliner-op :save-block}
          split-entry-b {:tx (protocol/tx->transit [datom-b])
                         :outliner-op :save-block}
          {:keys [self conn sql]} (make-server-self)
          _ (seed-db! conn)
          _ (apply-entries! self [one-entry])
          checksum-one (storage/get-checksum sql)
          recompute-one (sync-checksum/recompute-checksum @conn)
          pull-one [(d/pull @conn [:block/title :block/order] [:block/uuid block-a-uuid])
                    (d/pull @conn [:block/title :block/order] [:block/uuid block-b-uuid])]
          {:keys [self conn sql]} (make-server-self)
          _ (seed-db! conn)
          _ (apply-entries! self [split-entry-a split-entry-b])
          checksum-split (storage/get-checksum sql)
          recompute-split (sync-checksum/recompute-checksum @conn)
          pull-split [(d/pull @conn [:block/title :block/order] [:block/uuid block-a-uuid])
                      (d/pull @conn [:block/title :block/order] [:block/uuid block-b-uuid])]]
      (is (= recompute-one checksum-one))
      (is (= recompute-split checksum-split))
      (is (= checksum-one checksum-split))
      (is (= pull-one pull-split)))))

(deftest server-checksum-remains-correct-under-random-outliner-conflicts-test
  (testing "random insert/move/indent/outdent/delete with stale-client conflicts and undo/redo keeps checksum correct"
    (doseq [seed (range 31 35)]
      (let [{:keys [self conn sql]} (make-server-self)
            page-uuid (random-uuid)
            root-uuid (random-uuid)
            child-a-uuid (random-uuid)
            child-b-uuid (random-uuid)
            _ (d/transact! conn [{:block/uuid page-uuid
                                  :block/name (str "outliner-fuzz-page-" seed)
                                  :block/title (str "outliner-fuzz-page-" seed)}
                                 {:block/uuid root-uuid
                                  :block/title "root"
                                  :block/order "a0"
                                  :block/page [:block/uuid page-uuid]
                                  :block/parent [:block/uuid page-uuid]}
                                 {:block/uuid child-a-uuid
                                  :block/title "child-a"
                                  :block/order "a1"
                                  :block/page [:block/uuid page-uuid]
                                  :block/parent [:block/uuid root-uuid]}
                                 {:block/uuid child-b-uuid
                                  :block/title "child-b"
                                  :block/order "a2"
                                  :block/page [:block/uuid page-uuid]
                                  :block/parent [:block/uuid root-uuid]}])
            rng (seeded-rng (* seed 7919))]
        (loop [step 0
               t-before (storage/get-t sql)
               checksum-before (storage/get-checksum sql)
               undo-stack []
               redo-stack []]
          (when (< step 80)
            (let [db @conn
                  op (rand-int* rng 11)]
              (cond
                ;; explicit conflict scenario: delete parent then stale client inserts child under deleted parent
                (= op 0)
                (if-let [{:keys [delete-entry stale-add-entry]} (make-stale-add-after-delete-conflict rng db step)]
                  (let [delete-response (apply-batch-with-t! self t-before [delete-entry])
                        delete-state (assert-server-checksum-step! sql conn t-before checksum-before delete-response
                                                                   (str "seed " seed " step " step " delete-before-stale-add"))
                        stale-response (apply-batch-with-t! self (:t delete-state) [stale-add-entry])
                        stale-state (assert-server-checksum-step! sql conn (:t delete-state) (:checksum delete-state) stale-response
                                                                  (str "seed " seed " step " step " stale-add-after-delete"))]
                    (is (= "tx/reject" (:type stale-response))
                        (str "seed " seed " step " step " stale child insert should be rejected"))
                    (recur (inc step) (:t stale-state) (:checksum stale-state) undo-stack redo-stack))
                  (let [noop-response (apply-batch-with-t! self t-before [(no-op-rebase-entry)])
                        noop-state (assert-server-checksum-step! sql conn t-before checksum-before noop-response
                                                                 (str "seed " seed " step " step " fallback-noop"))]
                    (recur (inc step) (:t noop-state) (:checksum noop-state) undo-stack redo-stack)))

                ;; undo
                (= op 1)
                (if-let [{:keys [forward inverse]} (peek undo-stack)]
                  (let [entries (if (tx-entries-applicable? db inverse)
                                  inverse
                                  [(no-op-rebase-entry)])
                        response (apply-batch-with-t! self t-before entries)
                        state (assert-server-checksum-step! sql conn t-before checksum-before response
                                                            (str "seed " seed " step " step " undo"))]
                    (recur (inc step)
                           (:t state)
                           (:checksum state)
                           (pop undo-stack)
                           (if (:advanced? state)
                             (conj redo-stack {:forward forward :inverse inverse})
                             redo-stack)))
                  (let [noop-response (apply-batch-with-t! self t-before [(no-op-rebase-entry)])
                        noop-state (assert-server-checksum-step! sql conn t-before checksum-before noop-response
                                                                 (str "seed " seed " step " step " undo-noop"))]
                    (recur (inc step) (:t noop-state) (:checksum noop-state) undo-stack redo-stack)))

                ;; redo
                (= op 2)
                (if-let [{:keys [forward inverse]} (peek redo-stack)]
                  (let [entries (if (tx-entries-applicable? db forward)
                                  forward
                                  [(no-op-rebase-entry)])
                        response (apply-batch-with-t! self t-before entries)
                        state (assert-server-checksum-step! sql conn t-before checksum-before response
                                                            (str "seed " seed " step " step " redo"))]
                    (recur (inc step)
                           (:t state)
                           (:checksum state)
                           (if (:advanced? state)
                             (conj undo-stack {:forward forward :inverse inverse})
                             undo-stack)
                           (pop redo-stack)))
                  (let [noop-response (apply-batch-with-t! self t-before [(no-op-rebase-entry)])
                        noop-state (assert-server-checksum-step! sql conn t-before checksum-before noop-response
                                                                 (str "seed " seed " step " step " redo-noop"))]
                    (recur (inc step) (:t noop-state) (:checksum noop-state) undo-stack redo-stack)))

                :else
                (let [command (case op
                                3 (make-insert-command rng db step)
                                4 (make-random-move-command rng db step)
                                5 (make-random-indent-command rng db step)
                                6 (make-random-outdent-command rng db step)
                                7 (make-title-command rng db step)
                                8 {:forward [(make-random-delete-entry rng db)]
                                   :undoable? false}
                                9 (make-random-move-command rng db step)
                                10 (make-random-indent-command rng db step)
                                {:forward [(no-op-rebase-entry)]
                                 :undoable? false})
                      entries (if (tx-entries-applicable? db (:forward command))
                                (:forward command)
                                [(no-op-rebase-entry)])
                      response (apply-batch-with-t! self t-before entries)
                      state (assert-server-checksum-step! sql conn t-before checksum-before response
                                                          (str "seed " seed " step " step " op " op))
                      command-applied? (and (:undoable? command) (:advanced? state))
                      next-undo (if command-applied?
                                  (conj undo-stack {:forward (:forward command)
                                                    :inverse (:inverse command)})
                                  undo-stack)
                      next-redo (if (:advanced? state) [] redo-stack)]
                  (recur (inc step) (:t state) (:checksum state) next-undo next-redo))))))))))

(defn- seed-page-with-block-tree!
  [conn]
  (let [page-uuid (random-uuid)
        parent-uuid (random-uuid)
        child-a-uuid (random-uuid)
        child-b-uuid (random-uuid)
        now 1775549093572]
    (d/transact! conn [{:block/uuid page-uuid
                        :block/name "sync-repro-page"
                        :block/title "sync-repro-page"
                        :block/created-at now
                        :block/updated-at now}
                       {:block/uuid parent-uuid
                        :block/title "parent"
                        :block/parent [:block/uuid page-uuid]
                        :block/page [:block/uuid page-uuid]
                        :block/order "a0"
                        :block/created-at now
                        :block/updated-at now}
                       {:block/uuid child-a-uuid
                        :block/title "child-a"
                        :block/parent [:block/uuid parent-uuid]
                        :block/page [:block/uuid page-uuid]
                        :block/order "a1"
                        :block/created-at now
                        :block/updated-at now}
                       {:block/uuid child-b-uuid
                        :block/title "child-b"
                        :block/parent [:block/uuid parent-uuid]
                        :block/page [:block/uuid page-uuid]
                        :block/order "a2"
                        :block/created-at now
                        :block/updated-at now}])
    {:page-uuid page-uuid
     :parent-uuid parent-uuid
     :child-a-uuid child-a-uuid
     :child-b-uuid child-b-uuid}))

(deftest tx-batch-stale-retract-block-includes-current-descendants-test
  (testing "stale block retract should still delete descendants attached in current db"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          {:keys [parent-uuid child-a-uuid child-b-uuid]} (seed-page-with-block-tree! conn)
          t-before (storage/get-t sql)
          stale-delete-entry {:tx (protocol/tx->transit [[:db/retractEntity [:block/uuid parent-uuid]]])
                              :outliner-op :delete-blocks}
          response (with-redefs [ws/broadcast! (fn [& _] nil)]
                     (sync-handler/handle-tx-batch! self nil [stale-delete-entry] t-before))]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (number? (:t response)))
      (is (nil? (d/entity @conn [:block/uuid parent-uuid])))
      (is (nil? (d/entity @conn [:block/uuid child-a-uuid])))
      (is (nil? (d/entity @conn [:block/uuid child-b-uuid]))))))

(deftest tx-batch-cascade-invalidates-a-later-lookup-at-the-current-version-test
  (with-memory-sql
    (fn [sql]
      (let [conn (storage/open-conn sql)
            self #js {:sql sql :conn conn :schema-ready true}
            {:keys [page-uuid parent-uuid child-a-uuid]} (seed-page-with-block-tree! conn)
            t-before (storage/get-t sql)
            delete-id (random-uuid)
            insert-id (random-uuid)
            inserted-uuid (random-uuid)
            insert (fn [parent]
                     {:tx-id insert-id
                      :outliner-op :insert-blocks
                      :tx (protocol/tx->transit
                           [{:block/uuid inserted-uuid
                             :block/title "offline insert"
                             :block/parent [:block/uuid parent]
                             :block/page [:block/uuid page-uuid]
                             :block/order "a3"
                             :block/created-at 1775549093572
                             :block/updated-at 1775549093572}])})
            delete-entry {:tx-id delete-id
                          :outliner-op :delete-blocks
                          :tx (protocol/tx->transit [[:db/retractEntity [:block/uuid parent-uuid]]])}]
        (with-redefs [ws/broadcast! (fn [& _] nil)]
          ;; The child was moved under the parent while the deleting client was offline.
          (let [response (sync-handler/handle-tx-batch! self nil
                                                       [delete-entry (insert child-a-uuid)] t-before)
                after-delete (storage/get-t sql)]
            (is (= "tx/reject" (:type response)))
            (is (= "db transact failed" (:reason response)))
            (is (= [delete-id] (:success-tx-ids response)))
            (is (= insert-id (:failed-tx-id response)))
            (is (= [child-a-uuid] (:missing-block-uuids response)))
            (is (= (inc t-before) after-delete))
            (is (nil? (d/entity @conn [:block/uuid child-a-uuid])))
            (is (= "tx/batch/ok"
                   (:type (sync-handler/handle-tx-batch! self nil
                                                         [(insert page-uuid)] after-delete))))
            (is (= page-uuid (-> (d/entity @conn [:block/uuid inserted-uuid]) :block/parent :block/uuid)))
            (is (= (sync-checksum/recompute-checksum @conn) (storage/get-checksum sql)))))))))

(deftest tx-batch-stale-retract-page-includes-current-page-tree-test
  (testing "stale page retract should still delete page tree to avoid orphan blocks"
    (let [sql (test-sql/make-sql)
          conn (storage/open-conn sql)
          self #js {:sql sql
                    :conn conn
                    :schema-ready true}
          {:keys [page-uuid parent-uuid child-a-uuid child-b-uuid]} (seed-page-with-block-tree! conn)
          t-before (storage/get-t sql)
          stale-delete-entry {:tx (protocol/tx->transit [[:db/retractEntity [:block/uuid page-uuid]]])
                              :outliner-op :delete-page}
          response (with-redefs [ws/broadcast! (fn [& _] nil)]
                     (sync-handler/handle-tx-batch! self nil [stale-delete-entry] t-before))]
      (is (= "tx/batch/ok" (:type response)))
      (is (number? (:t-before response)))
      (when (number? (:t-before response))
        (is (= (:txs response)
               (storage/fetch-tx-since (.-sql self) (:t-before response)))))
      (is (number? (:t response)))
      (is (nil? (d/entity @conn [:block/uuid page-uuid])))
      (is (nil? (d/entity @conn [:block/uuid parent-uuid])))
      (is (nil? (d/entity @conn [:block/uuid child-a-uuid])))
      (is (nil? (d/entity @conn [:block/uuid child-b-uuid]))))))

(deftest sync-pull-is-blocked-when-graph-is-not-ready-for-use-test
  (async done
         (let [self #js {:env #js {"DB" :db}
                         :sql (empty-sql)}
               {:keys [request url]} (request-url "/sync/graph-1/pull?graph-id=graph-1&since=0")]
           (-> (p/with-redefs [index/<graph-sync-settings (fn [_db _graph-id]
                                                            (p/resolved {:graph-ready-for-use? false}))]
                 (p/let [resp (sync-handler/handle {:self self
                                                    :request request
                                                    :url url
                                                    :route {:handler :sync/pull}})
                         text (.text resp)
                         body (js->clj (js/JSON.parse text) :keywordize-keys true)]
                   (is (= 409 (.-status resp)))
                   (is (= "graph not ready" (:error body)))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest snapshot-download-is-blocked-when-graph-is-not-ready-for-use-test
  (async done
         (let [bucket #js {:put (fn [& _]
                                  (throw (js/Error. "should-not-upload-snapshot")))}
               self #js {:env #js {"DB" :db
                                   "LOGSEQ_SYNC_ASSETS" bucket}
                         :sql (empty-sql)}
               {:keys [request url]} (request-url)]
           (-> (p/with-redefs [index/<graph-sync-settings (fn [_db _graph-id]
                                                            (p/resolved {:graph-ready-for-use? false}))]
                 (p/let [resp (sync-handler/handle {:self self
                                                    :request request
                                                    :url url
                                                    :route {:handler :sync/snapshot-download}})
                         text (.text resp)
                         body (js->clj (js/JSON.parse text) :keywordize-keys true)]
                   (is (= 409 (.-status resp)))
                   (is (= "graph not ready" (:error body)))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(defn- with-url-property-test [cardinality run]
  (with-memory-sql-async
    (fn [sql]
      (storage/init-schema! sql)
      (let [conn (sqlite-export/create-conn)
            page-id (random-uuid)
            block-ids (vec (repeatedly 2 random-uuid))
            property (outliner-property/upsert-property!
                      conn nil {:logseq.property/type :url
                                :db/cardinality cardinality}
                      {:property-name "API URL"})
            _ (d/transact! conn
                           (into [{:block/uuid page-id :block/name "url-test" :block/title "URL test"
                                   :block/tags :logseq.class/Page
                                   :block/created-at 1 :block/updated-at 1}]
                                 (map-indexed
                                   (fn [index block-id]
                                     {:block/uuid block-id :block/title (str "URL block " index)
                                      :block/page [:block/uuid page-id]
                                      :block/parent [:block/uuid page-id]
                                      :block/order (str "a" index)
                                      :block/created-at 1 :block/updated-at 1})
                                   block-ids)))
            self #js {:sql sql :conn conn :schema-ready true}
            request (fn [method body encrypted?]
                      (sync-handler/handle-http
                        self
                        (semantic-json-request
                          (str (if (= method "PUT")
                                 (str "/semantic/blocks/" (first block-ids) "/properties/" (:block/uuid property))
                                 "/semantic/block-properties/batch-set")
                               "?graph-id=graph-1" (when encrypted? "&graph-e2ee=true"))
                          method body)))]
        (run {:conn conn :property property :block-ids block-ids :request request})))))

(defn- run-url-property-test! [done cardinality run]
  (-> (with-url-property-test cardinality run)
      (p/then (fn [] (done)))
      (p/catch (fn [error] (is false (str error)) (done)))))

(deftest semantic-url-property-accepts-values-and-reuses-native-identity-test
  (async done
    (run-url-property-test! done :db.cardinality/one
      (fn [{:keys [conn property block-ids request]}]
        (let [url "https://mapre.pages.dev/session/one"
              block #(d/entity @conn [:block/uuid (first block-ids)])
              value #(get (block) (:db/ident property))]
          (p/let [first-response (request "PUT" {:value url} false)
                  _ (is (= 200 (.-status first-response)))
                  before (value)
                  _ (is (= url (:block/title before)))
                  _ (is (= (:db/id property) (:db/id (:logseq.property/created-from-property before))))
                  repeat-response (request "PUT" {:value url} false)]
            (is (= 200 (.-status repeat-response)))
            (is (= (:block/uuid before) (:block/uuid (value))))))))))

(deftest semantic-url-property-batch-appends-and-resets-values-test
  (async done
    (run-url-property-test! done :db.cardinality/many
      (fn [{:keys [conn property block-ids request]}]
        (let [urls ["https://mapre.pages.dev/one" "https://mapre.pages.dev/two"]
              entry (fn [values] {:block-id (str (first block-ids))
                                 :property-id (str (:block/uuid property)) :value values})
              current #(get (d/entity @conn [:block/uuid (first block-ids)]) (:db/ident property))
              titles #(set (map :block/title (current)))]
          (p/let [first-response (request "POST" {:entries [(entry [(first urls)])]} false)
                  _ (is (= 200 (.-status first-response)))
                  append-response (request "POST" {:entries [(entry [(second urls)])]} false)
                  _ (is (= 200 (.-status append-response)))
                  _ (is (= (set urls) (titles)))
                  kept (some #(when (= (second urls) (:block/title %)) (:db/id %)) (current))
                  reset-response (request "POST" {:entries [(entry [(second urls)])]
                                                   :isResetExistingValues true} false)]
            (is (= 200 (.-status reset-response)))
            (is (= #{(second urls)} (titles)))
            (is (= [kept] (map :db/id (current))))))))))

(deftest semantic-url-property-invalid-batch-does-not-mutate-any-target-test
  (async done
    (run-url-property-test! done :db.cardinality/one
      (fn [{:keys [conn property block-ids request]}]
        (let [entries (mapv (fn [id value] {:block-id (str id)
                                           :property-id (str (:block/uuid property)) :value value})
                           block-ids ["https://mapre.pages.dev/valid" "invalid URL"])]
          (p/let [response (request "POST" {:entries entries} false)]
            (is (= 400 (.-status response)))
            (doseq [id block-ids]
              (is (nil? (get (d/entity @conn [:block/uuid id]) (:db/ident property)))))))))))

(deftest semantic-url-property-keeps-existing-ref-selectors-test
  (async done
    (run-url-property-test! done :db.cardinality/one
      (fn [{:keys [conn property block-ids request]}]
        (let [id (first block-ids)
              url "https://mapre.pages.dev/existing"
              _ (outliner-property/set-block-property! conn [:block/uuid id] (:db/ident property) url)
              existing (get (d/entity @conn [:block/uuid id]) (:db/ident property))]
          (p/let [response (request "PUT" {:value (str (:block/uuid existing))} false)]
            (is (= 200 (.-status response)))
            (is (= url (:block/title (get (d/entity @conn [:block/uuid id]) (:db/ident property)))))))))))

(deftest semantic-url-property-encrypted-graphs-reject-new-plaintext-values-test
  (async done
    (run-url-property-test! done :db.cardinality/one
      (fn [{:keys [conn property block-ids request]}]
        (p/let [single (request "PUT" {:value "https://mapre.pages.dev/private"} true)
                batch (request "POST" {:entries [{:block-id (str (first block-ids))
                                                   :property-id (str (:block/uuid property))
                                                   :value "https://mapre.pages.dev/private"}]} true)]
          (is (= 400 (.-status single)))
          (is (= 400 (.-status batch)))
          (is (nil? (get (d/entity @conn [:block/uuid (first block-ids)]) (:db/ident property)))))))))

(deftest semantic-url-property-retains-closed-choice-validation-test
  (async done
    (run-url-property-test! done :db.cardinality/one
      (fn [{:keys [conn property block-ids request]}]
        (let [choice-id (random-uuid)
              url "https://mapre.pages.dev/allowed"
              _ (d/transact! conn [{:block/uuid choice-id :block/title url
                                   :block/closed-value-property (:db/id property)}])]
          (p/let [accepted (request "PUT" {:value (str choice-id)} false)
                  _ (is (= 200 (.-status accepted)))
                  rejected (request "PUT" {:value "https://mapre.pages.dev/unlisted"} false)]
            (is (= 400 (.-status rejected)))
            (is (= choice-id (:block/uuid (get (d/entity @conn [:block/uuid (first block-ids)])
                                               (:db/ident property)))))))))))

(defn- with-tree-identity-test [done run]
  (-> (with-memory-sql-async
        (fn [sql]
          (storage/init-schema! sql)
          (let [conn (sqlite-export/create-conn)
                page-id (random-uuid)
                _ (d/transact! conn [{:block/uuid page-id :block/name "tree-identity"
                                     :block/title "Tree identity" :block/tags :logseq.class/Page
                                     :block/created-at 1 :block/updated-at 1}])
                self #js {:sql sql :conn conn :schema-ready true}
                request (fn [body]
                          (sync-handler/handle-http
                            self (semantic-json-request "/semantic/block-trees?graph-id=graph-1"
                                                        "POST" body)))]
            (run {:conn conn :page-id page-id :request request}))))
      (p/catch #(is false (str %)))
      (p/finally done)))

(deftest semantic-block-tree-client-identity-replays-without-overwriting-test
  (async done
    (with-tree-identity-test done
      (fn [{:keys [conn page-id request]}]
        (let [parent-id (random-uuid)
              child-id (random-uuid)
              body {:target-id (str page-id) :position "append"
                    :blocks [{:uuid (str parent-id) :title "Parent"
                              :children [{:uuid (str child-id) :title "Child"}]}]}]
          (p/let [first-response (request body)
                  first-body (.json first-response)
                  _ (is (= 201 (.-status first-response)))
                  _ (is (= (str parent-id) (aget first-body "blocks" 0 "uuid")))
                  _ (d/transact! conn [{:block/uuid parent-id :block/title "Human title"}])
                  replay (request (assoc-in body [:blocks 0 :title] "[[Unexpected replay page]]"))
                  replay-body (.json replay)]
            (is (= 201 (.-status replay)))
            (is (= (str child-id) (aget replay-body "blocks" 0 "children" 0 "uuid")))
            (is (= "Human title" (:block/title (d/entity @conn [:block/uuid parent-id]))))
            (is (empty? (d/datoms @conn :avet :block/name "unexpected replay page")))
            (is (= parent-id (get-in (d/entity @conn [:block/uuid child-id]) [:block/parent :block/uuid])))
            (is (= 2 (count (d/q '[:find [?b ...] :in $ ?p :where [?b :block/page ?p]] @conn (:db/id (d/entity @conn [:block/uuid page-id]))))))))))))

(deftest semantic-block-tree-rejects-invalid-or-conflicting-identities-before-mutation-test
  (async done
    (with-tree-identity-test done
      (fn [{:keys [conn page-id request]}]
        (let [id (random-uuid)
              other (random-uuid)]
          (p/let [created (request {:target-id (str page-id) :blocks [{:uuid (str id) :title "First"}]})
                  _ (is (= 201 (.-status created)))]
            (p/loop [cases [[{:uuid "bad" :title "Invalid"}]
                            [{:uuid (str other) :title "Duplicate"}
                             {:uuid (str other) :title "Duplicate"}]
                            [{:uuid (str other) :title "New parent"
                              :children [{:uuid (str id) :title "Wrong parent"}]}]
                            [{:uuid (str page-id) :title "Page collision"}]]]
              (when-let [nodes (first cases)]
                (p/let [response (request {:target-id (str page-id) :blocks nodes})]
                  (is (= 400 (.-status response)))
                  (is (nil? (d/entity @conn [:block/uuid other])))
                  (is (= "First" (:block/title (d/entity @conn [:block/uuid id]))))
                  (p/recur (next cases)))))))))))
