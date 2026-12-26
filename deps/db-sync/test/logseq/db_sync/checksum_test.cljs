(ns logseq.db-sync.checksum-test
  (:require ["fs" :as fs]
            [cljs.reader :as reader]
            [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [logseq.db :as ldb]
            [logseq.db-sync.checksum :as checksum]
            [logseq.db.frontend.schema :as db-schema]))

(defn- sample-db
  []
  (let [page-a-uuid (random-uuid)
        page-b-uuid (random-uuid)
        parent-uuid (random-uuid)
        child-uuid (random-uuid)]
    (-> (d/empty-db db-schema/schema)
        (d/db-with [{:db/id 1
                     :block/uuid page-a-uuid
                     :block/name "page-a"
                     :block/title "Page A"}
                    {:db/id 2
                     :block/uuid page-b-uuid
                     :block/name "page-b"
                     :block/title "Page B"}
                    {:db/id 3
                     :block/uuid parent-uuid
                     :block/title "Parent"
                     :block/parent 1
                     :block/page 1}
                    {:db/id 4
                     :block/uuid child-uuid
                     :block/title "Child"
                     :block/parent 3
                     :block/page 1}]))))

(defn- assert-incremental=full!
  [db-before checksum-before tx-data]
  (let [tx-report (d/with db-before tx-data)
        full (checksum/recompute-checksum (:db-after tx-report))
        incremental (checksum/update-checksum checksum-before tx-report)]
    (is (= full incremental)
        (str "Expected checksum parity for tx-data: " (pr-str tx-data)))
    {:db (:db-after tx-report)
     :checksum incremental}))

(defn- load-rebased-retract-checksum-fixture
  []
  (let [payload (-> (.readFileSync fs "test/logseq/db_sync/fixtures/rebased_retract_checksum_payload.edn" "utf8")
                    reader/read-string)]
    {:db-before (ldb/read-transit-str (:db-before payload))
     :db-after (ldb/read-transit-str (:db-after payload))
     :tx-data (ldb/read-transit-str (:tx-data payload))}))

(defn- load-parent-order-rebase-checksum-fixture
  []
  (let [payload (-> (.readFileSync fs "test/logseq/db_sync/fixtures/parent_order_rebase_checksum_payload.edn" "utf8")
                    reader/read-string)]
    {:db-before (ldb/read-transit-str (:db-before payload))
     :db-after (ldb/read-transit-str (:db-after payload))
     :tx-data (ldb/read-transit-str (:tx-data payload))}))

(deftest checksum-ignores-unrelated-datoms-test
  (testing "recompute and incremental checksums ignore unrelated datoms"
    (let [db-before (sample-db)
          checksum-before (checksum/recompute-checksum db-before)
          tx-data [[:db/add 4 :block/updated-at 1773661308002]
                   [:db/add 4 :logseq.property/created-by-ref 99]]
          tx-report (d/with db-before tx-data)]
      (is (= checksum-before
             (checksum/recompute-checksum (:db-after tx-report))))
      (is (= checksum-before
             (checksum/update-checksum checksum-before tx-report))))))

(deftest unicode-snapshot-and-journal-checksum-parity-test
  ;; The OCaml Native and Melange checksum tests use the same logical data.
  (let [u (uuid "0180a55d-0000-7000-0000-000000000001")
        base (d/db-with (d/empty-db db-schema/schema)
                        [{:db/id 1 :block/uuid u :block/name "𐐷-café"
                          :block/title "中文🙂 café e\u0301"}])
        initial (checksum/recompute-checksum base)
        edited (assert-incremental=full! base initial [[:db/add 1 :block/title "漢字🚀 hélène"]])
        encrypted (assert-incremental=full! (:db edited) (:checksum edited)
                                           [{:db/ident :logseq.kv/graph-rtc-e2ee? :kv/value true}])]
    (is (= "33be0e894dfdda13" initial))
    (is (= "f6316f9583773d55" (:checksum edited)))
    (is (= "3960442260e738d6" (:checksum encrypted)))))

(deftest incremental-checksum-follows-tag-eligibility-after-ident-change-test
  (let [base (d/db-with (d/empty-db db-schema/schema)
                        [{:db/id 1 :db/ident :logseq.class/Page}
                         {:db/id 2 :block/uuid (random-uuid) :block/tags [1]
                          :block/title "Page identified only by tag"}])
        initial (checksum/recompute-checksum base)
        renamed (assert-incremental=full! base initial
                                         [[:db/add 1 :db/ident :test/ordinary-tag]])]
    (is (not= "0000000000000000" initial))
    (is (= "0000000000000000" (:checksum renamed)))))

(deftest checksum-uses-content-checksum-of-offloaded-title-test
  (let [u (uuid "0180a55d-0000-7000-0000-000000000001")
        base (d/db-with (d/empty-db db-schema/schema) [{:db/id 1 :block/uuid u :block/name "page"}])
        stored (assert-incremental=full!
                base (checksum/recompute-checksum base)
                [[:db/add 1 :block/title ""]
                 [:db/add 1 :logseq.property.sync/large-title-object
                  {:asset-type "txt" :asset-uuid "title-1" :title-checksum "94521b08dcca334a"}]])
        next-title (assert-incremental=full!
                    (:db stored) (:checksum stored)
                    [[:db/add 1 :logseq.property.sync/large-title-object
                      {:asset-type "txt" :asset-uuid "title-2" :title-checksum "94521b08dcca334b"}]])]
    (is (= "520f1b407ce46f48" (:checksum stored)))
    (is (not= (:checksum stored) (:checksum next-title)))))

(deftest incremental-checksum-matches-recompute-on-rebased-retract-entity-log-repro-test
  (testing "incremental checksum should equal full recompute on rebased retract-entity replay payload"
    (let [{:keys [db-before db-after tx-data]} (load-rebased-retract-checksum-fixture)
          checksum-before (checksum/recompute-checksum db-before)
          tx-report {:db-before db-before
                     :db-after db-after
                     :tx-data tx-data}
          full (checksum/recompute-checksum db-after)
          incremental (checksum/update-checksum checksum-before tx-report)]
      (is (not= checksum-before full))
      (is (= full incremental)))))

(deftest incremental-checksum-matches-recompute-on-parent-order-rebase-log-repro-test
  (testing "incremental checksum should equal full recompute on parent/order rebase payload"
    (let [{:keys [db-before db-after tx-data]} (load-parent-order-rebase-checksum-fixture)
          checksum-before (checksum/recompute-checksum db-before)
          tx-report {:db-before db-before
                     :db-after db-after
                     :tx-data tx-data}
          full (checksum/recompute-checksum db-after)
          incremental (checksum/update-checksum checksum-before tx-report)]
      (is (= full incremental)))))

(deftest incremental-checksum-matches-recompute-on-replace-datom-test
  (testing "incremental checksum matches full recompute when replacing existing values"
    (let [db-before (sample-db)
          tx-report (d/with db-before [[:db/add 4 :block/title "Child updated"]
                                       [:db/add 1 :block/name "page-a-updated"]])]
      (is (= (checksum/recompute-checksum (:db-after tx-report))
             (checksum/update-checksum (checksum/recompute-checksum db-before) tx-report))))))

(deftest incremental-checksum-matches-recompute-across-mixed-mutations-test
  (testing "incremental checksum stays equal to full recompute across typical tx sequences"
    (let [db0 (sample-db)
          new-block-uuid (random-uuid)
          {:keys [db checksum]} (reduce
                                 (fn [{:keys [db checksum]} {:keys [tx-data]}]
                                   (assert-incremental=full! db checksum tx-data))
                                 {:db db0
                                  :checksum (checksum/recompute-checksum db0)}
                                 [{:tx-data [[:db/add 4 :block/title "Child edited"]]}
                                  {:tx-data [[:db/add 1 :block/name "page-a-renamed"]
                                             [:db/add 1 :block/title "Page A Renamed"]]}
                                  {:tx-data [[:db/add 4 :block/parent 2]
                                             [:db/add 4 :block/page 2]]}
                                  {:tx-data [[:db/add -1 :block/uuid new-block-uuid]
                                             [:db/add -1 :block/title "New block"]
                                             [:db/add -1 :block/parent 2]
                                             [:db/add -1 :block/page 2]]}
                                  {:tx-data [[:db/retract 3 :block/title "Parent"]]}
                                  {:tx-data [[:db/retractEntity [:block/uuid new-block-uuid]]]}
                                  {:tx-data [[:db/add 4 :block/updated-at 1773661308002]]}])]
      (is (= checksum (checksum/recompute-checksum db))))))

(deftest incremental-checksum-uses-recompute-when-initial-checksum-missing-test
  (testing "nil initial checksum uses db-before recompute as baseline"
    (let [db-before (sample-db)
          tx-report (d/with db-before [[:db/add 4 :block/title "Child updated"]])]
      (is (= (checksum/recompute-checksum (:db-after tx-report))
             (checksum/update-checksum nil tx-report))))))

(deftest checksum-e2ee-ignores-title-and-name-test
  (testing "with E2EE enabled, checksum ignores title/name changes for both modes"
    (let [db-before (-> (sample-db)
                        (d/db-with [{:db/ident :logseq.kv/graph-rtc-e2ee?
                                     :kv/value true}]))
          checksum-before (checksum/recompute-checksum db-before)
          tx-report (d/with db-before [[:db/add 4 :block/title "Encrypted title update"]
                                       [:db/add 1 :block/name "encrypted-name-update"]])]
      (is (= checksum-before
             (checksum/recompute-checksum (:db-after tx-report))))
      (is (= checksum-before
             (checksum/update-checksum checksum-before tx-report))))))

(deftest incremental-checksum-recomputes-when-e2ee-mode-toggles-test
  (testing "incremental checksum falls back to full recompute when E2EE mode changes"
    (let [db-before (sample-db)
          tx-report (d/with db-before [{:db/ident :logseq.kv/graph-rtc-e2ee?
                                        :kv/value true}])]
      (is (= (checksum/recompute-checksum (:db-after tx-report))
             (checksum/update-checksum (checksum/recompute-checksum db-before) tx-report))))))

(deftest incremental-checksum-matches-recompute-when-referenced-entity-disappears-test
  (testing "incremental checksum tracks blocks whose parent/page UUID becomes unresolved after retracting referenced entities"
    (let [db-before (sample-db)
          before-checksum (checksum/recompute-checksum db-before)
          tx-report (d/with db-before [[:db/retractEntity 3]
                                       [:db/retractEntity 1]])
          db-after (:db-after tx-report)
          full (checksum/recompute-checksum db-after)
          incremental (checksum/update-checksum before-checksum tx-report)]
      (is (not= before-checksum full))
      (is (= full incremental)))))

(deftest incremental-checksum-matches-recompute-when-parent-uuid-changes-test
  (testing "incremental checksum tracks children whose normalized parent UUID changes via parent :block/uuid update"
    (let [db-before (sample-db)
          before-checksum (checksum/recompute-checksum db-before)
          tx-report (d/with db-before [[:db/add 3 :block/uuid (random-uuid)]])
          db-after (:db-after tx-report)
          full (checksum/recompute-checksum db-after)
          incremental (checksum/update-checksum before-checksum tx-report)]
      (is (not= before-checksum full))
      (is (= full incremental)))))

(deftest incremental-checksum-matches-recompute-when-page-uuid-changes-test
  (testing "incremental checksum tracks blocks whose normalized page UUID changes via page :block/uuid update"
    (let [db-before (sample-db)
          before-checksum (checksum/recompute-checksum db-before)
          tx-report (d/with db-before [[:db/add 1 :block/uuid (random-uuid)]])
          db-after (:db-after tx-report)
          full (checksum/recompute-checksum db-after)
          incremental (checksum/update-checksum before-checksum tx-report)]
      (is (not= before-checksum full))
      (is (= full incremental)))))

(deftest incremental-checksum-matches-recompute-when-parent-uuid-changes-on-ineligible-target-test
  (testing "incremental checksum tracks children when parent UUID changes on a non-checksum-eligible target entity"
    (let [db-before (-> (d/empty-db db-schema/schema)
                        (d/db-with [{:db/id 1
                                     :block/uuid (random-uuid)
                                     :block/name "page-a"
                                     :block/title "Page A"}
                                    {:db/id 2
                                     :block/uuid (random-uuid)
                                     :block/title "Orphan parent"}
                                    {:db/id 3
                                     :block/uuid (random-uuid)
                                     :block/title "Child"
                                     :block/parent 2
                                     :block/page 1}]))
          before-checksum (checksum/recompute-checksum db-before)
          tx-report (d/with db-before [[:db/add 2 :block/uuid (random-uuid)]])
          db-after (:db-after tx-report)
          full (checksum/recompute-checksum db-after)
          incremental (checksum/update-checksum before-checksum tx-report)]
      (is (not= before-checksum full))
      (is (= full incremental)))))

(deftest incremental-checksum-matches-recompute-when-ineligible-referenced-entity-is-retracted-test
  (testing "incremental checksum tracks children when normalized tx data retracts a referenced non-checksum-eligible entity"
    (let [parent-uuid (random-uuid)
          child-uuid (random-uuid)
          page-uuid (random-uuid)
          db-before (-> (d/empty-db db-schema/schema)
                        (d/db-with [{:db/id 1
                                     :block/uuid page-uuid
                                     :block/name "page-a"
                                     :block/title "Page A"}
                                    {:db/id 2
                                     :block/uuid parent-uuid
                                     :block/title "Orphan parent"}
                                    {:db/id 3
                                     :block/uuid child-uuid
                                     :block/title "Child"
                                     :block/parent 2
                                     :block/page 1}]))
          before-checksum (checksum/recompute-checksum db-before)
          tx-report* (d/with db-before [[:db/retractEntity [:block/uuid parent-uuid]]])
          tx-report (assoc tx-report*
                           :tx-data [[:db/retractEntity [:block/uuid parent-uuid]]])
          full (checksum/recompute-checksum (:db-after tx-report))
          incremental (checksum/update-checksum before-checksum tx-report)]
      (is (not= before-checksum full))
      (is (= full incremental)))))

(deftest incremental-checksum-matches-recompute-when-block-is-readded-test
  (testing "incremental checksum remains equal to recompute when a block is deleted and re-added with the same UUID"
    (let [db0 (sample-db)
          checksum0 (checksum/recompute-checksum db0)
          child-uuid (:block/uuid (d/entity db0 4))
          parent-uuid (:block/uuid (d/entity db0 3))
          page-uuid (:block/uuid (d/entity db0 1))
          {:keys [db checksum]} (assert-incremental=full! db0 checksum0 [[:db/retractEntity [:block/uuid child-uuid]]])]
      (assert-incremental=full! db checksum [{:db/id -1
                                              :block/uuid child-uuid
                                              :block/title "Child"
                                              :block/parent [:block/uuid parent-uuid]
                                              :block/page [:block/uuid page-uuid]}]))))

(deftest incremental-checksum-matches-recompute-when-block-is-readded-with-uuid-tempid-test
  (testing "server rebase txs can delete and recreate the same block using a UUID string tempid"
    (let [db0 (sample-db)
          checksum0 (checksum/recompute-checksum db0)
          block-uuid (random-uuid)
          block-tempid (str block-uuid)
          page-uuid (:block/uuid (d/entity db0 1))
          parent-uuid (:block/uuid (d/entity db0 3))
          tx-data [[:db/add block-tempid :block/uuid block-uuid 536871536]
                   [:db/add block-tempid :block/title "undo redo block" 536871536]
                   [:db/add block-tempid :block/parent [:block/uuid parent-uuid] 536871536]
                   [:db/add block-tempid :block/order "a0" 536871536]
                   [:db/add block-tempid :block/page [:block/uuid page-uuid] 536871536]]
          {:keys [db checksum]} (assert-incremental=full! db0 checksum0 tx-data)
          {:keys [db checksum]} (assert-incremental=full! db checksum [[:db/retractEntity [:block/uuid block-uuid]]])]
      (assert-incremental=full!
       db
       checksum
       [[:db/add block-tempid :block/uuid block-uuid 536871538]
        [:db/add block-tempid :block/title "undo redo block" 536871538]
        [:db/add block-tempid :block/parent [:block/uuid parent-uuid] 536871538]
        [:db/add block-tempid :block/order "a0" 536871538]
        [:db/add block-tempid :block/page [:block/uuid page-uuid] 536871538]]))))

(deftest incremental-checksum-matches-recompute-with-normalized-vector-tx-data-test
  (testing "incremental checksum tracks normalized tx vectors persisted in server tx_log"
    (let [db-before (sample-db)
          checksum-before (checksum/recompute-checksum db-before)
          block-uuid (random-uuid)
          block-tempid (str block-uuid)
          parent-uuid (:block/uuid (d/entity db-before 3))
          page-uuid (:block/uuid (d/entity db-before 1))
          normalized-tx-data [[:db/add block-tempid :block/uuid block-uuid 536871538]
                              [:db/add block-tempid :block/title "normalized block" 536871538]
                              [:db/add block-tempid :block/parent [:block/uuid parent-uuid] 536871538]
                              [:db/add block-tempid :block/order "a0" 536871538]
                              [:db/add block-tempid :block/page [:block/uuid page-uuid] 536871538]]
          tx-report (d/with db-before normalized-tx-data)
          full (checksum/recompute-checksum (:db-after tx-report))
          incremental (checksum/update-checksum
                       checksum-before
                       (assoc tx-report :tx-data normalized-tx-data))]
      (is (not= checksum-before full))
      (is (= full incremental)))))

(deftest incremental-checksum-matches-recompute-when-delete-tree-undo-and-delete-again-test
  (testing "incremental checksum matches recompute across delete-tree, undo-all, then delete-tree-again"
    (let [db0 (sample-db)
          parent-uuid (:block/uuid (d/entity db0 3))
          child-uuid (:block/uuid (d/entity db0 4))
          page-uuid (:block/uuid (d/entity db0 1))
          tx-seq [{:tx-data [[:db/retractEntity [:block/uuid child-uuid]]
                             [:db/retractEntity [:block/uuid parent-uuid]]]}
                  {:tx-data [{:db/id -1
                              :block/uuid parent-uuid
                              :block/title "Parent"
                              :block/parent [:block/uuid page-uuid]
                              :block/page [:block/uuid page-uuid]}
                             {:db/id -2
                              :block/uuid child-uuid
                              :block/title "Child"
                              :block/parent [:block/uuid parent-uuid]
                              :block/page [:block/uuid page-uuid]}]}
                  {:tx-data [[:db/retractEntity [:block/uuid child-uuid]]
                             [:db/retractEntity [:block/uuid parent-uuid]]]}]
          {:keys [db checksum]} (reduce
                                 (fn [{:keys [db checksum]} {:keys [tx-data]}]
                                   (assert-incremental=full! db checksum tx-data))
                                 {:db db0
                                  :checksum (checksum/recompute-checksum db0)}
                                 tx-seq)]
      (is (= checksum (checksum/recompute-checksum db))))))

(deftest recompute-checksum-diagnostics-includes-relevant-attrs-test
  (testing "diagnostics includes checksum attrs and block values used for checksum export"
    (let [db (sample-db)
          {:keys [checksum attrs blocks e2ee?]} (checksum/recompute-checksum-diagnostics db)
          child-uuid (:block/uuid (d/entity db 4))
          child-parent-uuid (:block/uuid (:block/parent (d/entity db 4)))
          child-page-uuid (:block/uuid (:block/page (d/entity db 4)))
          child (some #(when (= child-uuid (:block/uuid %)) %) blocks)]
      (is (false? e2ee?))
      (is (= (checksum/recompute-checksum db) checksum))
      (is (= #{:block/uuid :block/title :block/name :block/parent :block/page :block/order}
             (set attrs)))
      (is (= 4 (count blocks)))
      (is (= child-parent-uuid (:block/parent child)))
      (is (= child-page-uuid (:block/page child)))
      (is (string? (:block/title child))))))

(deftest recompute-checksum-diagnostics-omits-title-and-name-in-e2ee-test
  (testing "diagnostics for E2EE graphs omits title/name from checksum attrs and export blocks"
    (let [db (-> (sample-db)
                 (d/db-with [{:db/ident :logseq.kv/graph-rtc-e2ee?
                              :kv/value true}]))
          {:keys [checksum attrs blocks e2ee?]} (checksum/recompute-checksum-diagnostics db)]
      (is e2ee?)
      (is (= (checksum/recompute-checksum db) checksum))
      (is (= #{:block/uuid :block/parent :block/page :block/order}
             (set attrs)))
      (is (every? #(not (contains? % :block/title)) blocks))
      (is (every? #(not (contains? % :block/name)) blocks)))))

(deftest incremental-checksum-is-invariant-across-tx-partitioning-test
  (testing "incremental checksum converges to the same value regardless of tx partitioning"
    (let [db0 (sample-db)
          tx-a [[:db/add 4 :block/order "aBL"]
                [:db/add 4 :block/title "Child v2"]]
          tx-b [[:db/add 3 :block/order "aBK"]
                [:db/add 4 :block/parent 2]
                [:db/add 4 :block/page 2]]
          one-shot-report (d/with db0 (into tx-a tx-b))
          one-shot-checksum (checksum/update-checksum (checksum/recompute-checksum db0)
                                                      one-shot-report)
          checksum0 (checksum/recompute-checksum db0)
          report-a (d/with db0 tx-a)
          checksum-a (checksum/update-checksum checksum0 report-a)
          db-a (:db-after report-a)
          report-b (d/with db-a tx-b)
          checksum-b (checksum/update-checksum checksum-a report-b)
          db-final (:db-after report-b)
          full-final (checksum/recompute-checksum db-final)]
      (is (= full-final one-shot-checksum))
      (is (= full-final checksum-b))
      (is (= one-shot-checksum checksum-b)))))

(deftest incremental-checksum-is-invariant-across-commuting-batch-order-test
  (testing "incremental checksum converges when commuting tx batches are applied in different order"
    (let [db0 (sample-db)
          checksum0 (checksum/recompute-checksum db0)
          tx-a [[:db/add 3 :block/title "Parent v2"]
                [:db/add 4 :block/order "a9"]]
          tx-b [[:db/add 1 :block/name "page-a-v2"]
                [:db/add 2 :block/title "Page B v2"]]
          report-a (d/with db0 tx-a)
          checksum-a (checksum/update-checksum checksum0 report-a)
          db-a (:db-after report-a)
          report-b-after-a (d/with db-a tx-b)
          checksum-ab (checksum/update-checksum checksum-a report-b-after-a)
          db-ab (:db-after report-b-after-a)
          full-ab (checksum/recompute-checksum db-ab)

          report-b (d/with db0 tx-b)
          checksum-b (checksum/update-checksum checksum0 report-b)
          db-b (:db-after report-b)
          report-a-after-b (d/with db-b tx-a)
          checksum-ba (checksum/update-checksum checksum-b report-a-after-b)
          db-ba (:db-after report-a-after-b)
          full-ba (checksum/recompute-checksum db-ba)]
      (is (= full-ab full-ba))
      (is (= full-ab checksum-ab))
      (is (= full-ba checksum-ba))
      (is (= checksum-ab checksum-ba)))))

(deftest incremental-checksum-is-invariant-across-intra-batch-datom-order-test
  (testing "incremental checksum converges when same tx-data uses different datom order"
    (let [db0 (sample-db)
          checksum0 (checksum/recompute-checksum db0)
          uuid-a (random-uuid)
          uuid-b (random-uuid)
          tx-order-a [{:db/id -1
                       :block/uuid uuid-a
                       :block/title "Inserted A"
                       :block/order "a5"
                       :block/parent 3
                       :block/page 1}
                      {:db/id -2
                       :block/uuid uuid-b
                       :block/title "Inserted B"
                       :block/order "a6"
                       :block/parent 3
                       :block/page 1}]
          tx-order-b (vec (reverse tx-order-a))
          report-a (d/with db0 tx-order-a)
          db-a (:db-after report-a)
          full-a (checksum/recompute-checksum db-a)
          incremental-a (checksum/update-checksum checksum0 report-a)
          report-b (d/with db0 tx-order-b)
          db-b (:db-after report-b)
          full-b (checksum/recompute-checksum db-b)
          incremental-b (checksum/update-checksum checksum0 report-b)]
      (is (= full-a full-b))
      (is (= full-a incremental-a))
      (is (= full-b incremental-b))
      (is (= incremental-a incremental-b)))))

(deftest incremental-checksum-handles-rebase-like-toggle-churn-test
  (testing "incremental checksum uses net tuple delta when batch contains add/retract/add churn"
    (let [db0 (sample-db)
          checksum0 (checksum/recompute-checksum db0)
          ;; Simulate rebase churn on a tuple absent in db0: add -> retract -> add
          report-1 (d/with db0 [[:db/add 4 :block/order "aBL"]])
          db1 (:db-after report-1)
          report-2 (d/with db1 [[:db/retract 4 :block/order "aBL"]])
          db2 (:db-after report-2)
          report-3 (d/with db2 [[:db/add 4 :block/order "aBL"]])
          db3 (:db-after report-3)
          batch-report {:db-before db0
                        :db-after db3
                        :tx-data (vec (concat (:tx-data report-1)
                                              (:tx-data report-2)
                                              (:tx-data report-3)))}
          full-final (checksum/recompute-checksum db3)
          incremental (checksum/update-checksum checksum0 batch-report)]
      (is (not= checksum0 full-final))
      (is (= full-final incremental)))))

(deftest incremental-checksum-handles-transient-entity-churn-in-one-batch-test
  (testing "incremental checksum remains stable when a newly created block is retracted in the same batch"
    (let [db0 (sample-db)
          checksum0 (checksum/recompute-checksum db0)
          page-id 1
          parent-id 3
          transient-uuid (random-uuid)
          report-1 (d/with db0 [{:db/id -1
                                 :block/uuid transient-uuid
                                 :block/title "Transient"
                                 :block/parent parent-id
                                 :block/page page-id}])
          db1 (:db-after report-1)
          report-2 (d/with db1 [[:db/retractEntity [:block/uuid transient-uuid]]])
          db2 (:db-after report-2)
          batch-report {:db-before db0
                        :db-after db2
                        :tx-data (vec (concat (:tx-data report-1)
                                              (:tx-data report-2)))}
          full-final (checksum/recompute-checksum db2)
          incremental (checksum/update-checksum checksum0 batch-report)]
      (is (= checksum0 full-final))
      (is (= full-final incremental)))))

(deftest incremental-checksum-handles-new-entity-attr-replacement-in-one-batch-test
  (testing "incremental checksum cancels replaced attrs on entities created inside the same batch"
    (let [db0 (sample-db)
          checksum0 (checksum/recompute-checksum db0)
          page-id 1
          parent-id 3
          transient-uuid (random-uuid)
          report-1 (d/with db0 [{:db/id -1
                                 :block/uuid transient-uuid
                                 :block/title "Transient"
                                 :block/order "a1"
                                 :block/parent parent-id
                                 :block/page page-id}])
          db1 (:db-after report-1)
          report-2 (d/with db1 [[:db/add [:block/uuid transient-uuid] :block/order "a2"]])
          db2 (:db-after report-2)
          batch-report {:db-before db0
                        :db-after db2
                        :tx-data (vec (concat (:tx-data report-1)
                                              (:tx-data report-2)))}
          full-final (checksum/recompute-checksum db2)
          incremental (checksum/update-checksum checksum0 batch-report)]
      (is (= full-final incremental)))))

(deftest incremental-checksum-matches-recompute-with-duplicate-block-uuid-tx-churn-test
  (testing "incremental checksum stays equal to recompute when tx-data retracts+adds the same :block/uuid in one tx"
    (let [db0 (sample-db)
          shared-uuid (random-uuid)
          db1 (:db-after (d/with db0 [{:db/id 5
                                       :block/uuid shared-uuid
                                       :block/title "Peer"
                                       :block/parent 1
                                       :block/page 1}]))
          original-parent-uuid (:block/uuid (d/entity db1 3))
          ;; a real tx id: a datom whose tx is below tx0 (200 here before)
          ;; is missed by (d/datoms db :eavt 3) and d/entity, and returned
          ;; by a walk of the whole :eavt index or of :block/uuid in :avet
          tx (inc (:max-tx db1))
          tx-data [(d/datom 3 :block/uuid original-parent-uuid tx false)
                   (d/datom 5 :block/uuid shared-uuid tx false)
                   (d/datom 3 :block/uuid shared-uuid tx true)
                   (d/datom 3 :block/order "a9" tx true)]
          tx-report (d/with db1 tx-data)
          db-before (:db-before tx-report)
          checksum-before (checksum/recompute-checksum db-before)
          full (checksum/recompute-checksum (:db-after tx-report))
          incremental (checksum/update-checksum checksum-before tx-report)]
      (is (= full incremental)))))

(deftest incremental-checksum-matches-recompute-for-entity-with-two-block-uuids-test
  (testing "an edit of an entity whose stored datoms hold 2 :block/uuid values (init-db does not check cardinality) keeps the incremental checksum equal to the recompute, which counts the entity once per uuid datom"
    (let [db (d/init-db (map (fn [[e a v]] (d/datom e a v))
                             [[1 :block/uuid (random-uuid)] [1 :block/name "page-a"]
                              [2 :block/uuid (random-uuid)] [2 :block/uuid (random-uuid)]
                              [2 :block/title "Block"] [2 :block/page 1]])
                        db-schema/schema)
          tx-report (d/with db [[:db/add 2 :block/title "Block edited"]])
          checksum-before (checksum/recompute-checksum (:db-before tx-report))]
      (is (= (checksum/recompute-checksum (:db-after tx-report))
             (checksum/update-checksum checksum-before tx-report))))))

(deftest checksum-ignores-non-page-non-block-entities-test
  (testing "entities with uuid but without page semantics do not affect checksum"
    (let [db0 (sample-db)
          checksum0 (checksum/recompute-checksum db0)
          internal-uuid (random-uuid)
          tx-report (d/with db0 [{:db/id -1
                                  :block/uuid internal-uuid
                                  :block/order "zz"}])
          db1 (:db-after tx-report)
          full1 (checksum/recompute-checksum db1)
          incremental1 (checksum/update-checksum checksum0 tx-report)
          tx-report-2 (d/with db1 [[:db/add [:block/uuid internal-uuid] :block/order "aa"]])
          full2 (checksum/recompute-checksum (:db-after tx-report-2))
          incremental2 (checksum/update-checksum full1 tx-report-2)]
      (is (= checksum0 full1))
      (is (= checksum0 incremental1))
      (is (= checksum0 full2))
      (is (= full2 incremental2)))))

(deftest derived-import-attributes-do-not-rescan-entities
  (let [db (sample-db)
        checksum-before (checksum/recompute-checksum db)
        tx [[:db/add 3 :block/tx-id 100]
            [:db/add 3 :block/refs 2]
            [:db/add 4 :block/tx-id 100]]
        report (d/with db tx)
        entity-fn d/entity]
    (doseq [tx-data [(:tx-data report) tx]]
      (let [entity-reads (atom 0)
            actual (with-redefs [d/entity (fn [db eid]
                                            (when (int? eid) (swap! entity-reads inc))
                                            (entity-fn db eid))]
                     (checksum/update-checksum checksum-before (assoc report :tx-data tx-data)))]
        (is (= checksum-before actual))
        (is (zero? @entity-reads)
            "Derived import attributes cannot change the checksum or require entity scans")))
    (is (= (checksum/recompute-checksum (:db-after report))
           (checksum/update-checksum nil report))
        "An invalid initial checksum is still repaired")
    (assert-incremental=full! db checksum-before
                              (conj tx [:db/add 3 :block/title "Changed title"]))))

;; A reference recompute written from the definition, independent of the
;; production code paths: for each :block/uuid datom (avet order), when its
;; entity is eligible, the set of its [uuid attr value] tuples, parent and page
;; as their uuids; each tuple digested as FNV-1a and djb2 over
;; "<uuid>\u001f<attr>\u001f<value>", the digests summed mod 2^32.
(defn- reference-fold
  [[fnv djb] s]
  (reduce (fn [[fnv djb] i]
            (let [code (.charCodeAt s i)]
              [(bit-or (js/Math.imul (bit-xor fnv code) 16777619) 0)
               (bit-or (+ (js/Math.imul djb 33) code) 0)]))
          [fnv djb]
          (range (count s))))

(defn- reference-checksum
  [db]
  (let [e2ee? (ldb/get-graph-rtc-e2ee? db)
        attrs (cond-> #{:block/uuid :block/parent :block/page :block/order}
                (not e2ee?) (into #{:block/title :block/name}))
        tag-eids (set (keep #(d/entid db %)
                            [:logseq.class/Page :logseq.class/Journal :logseq.class/Tag :logseq.class/Property]))
        first-v (fn [eid attr] (:v (first (d/datoms db :eavt eid attr))))
        eligible? (fn [eid]
                    (and (uuid? (first-v eid :block/uuid))
                         (not (first-v eid :logseq.property/built-in?))
                         (or (some #(contains? tag-eids (:v %)) (d/datoms db :eavt eid :block/tags))
                             (seq (d/datoms db :eavt eid :block/page))
                             (seq (d/datoms db :eavt eid :block/name)))))
        tuples (fn [eid]
                 (let [entity-uuid (first-v eid :block/uuid)]
                   (->> (d/datoms db :eavt eid)
                        (filter #(contains? attrs (:a %)))
                        (map (fn [{:keys [a v]}]
                               [entity-uuid a (if (contains? #{:block/parent :block/page} a)
                                                (first-v v :block/uuid)
                                                v)]))
                        set)))
        digest (fn [[entity-uuid a v]]
                 (-> [2166136261 5381]
                     (reference-fold (str entity-uuid))
                     (reference-fold "\u001f")
                     (reference-fold (str a))
                     (reference-fold "\u001f")
                     (reference-fold (if (some? v) (str v) ""))))
        [fnv djb] (->> (d/datoms db :avet :block/uuid)
                       (mapcat (fn [{:keys [e]}] (when (eligible? e) (tuples e))))
                       (map digest)
                       (reduce (fn [[a b] [c d]] [(bit-or (+ a c) 0) (bit-or (+ b d) 0)])
                               [0 0]))
        hex (fn [n] (.padStart (.toString (unsigned-bit-shift-right n 0) 16) 8 "0"))]
    (str (hex fnv) (hex djb))))

(defn- edge-case-db
  "Fixed uuids: pages by name and by tag only, built-in pages (true and
  false), blocks whose parent or page has no uuid, an entity with a uuid and
  nothing else, an entity without a uuid, and a non-page tag."
  []
  (let [u #(uuid (str "00000000-0000-4000-8000-" (.padStart (str %) 12 "0")))]
    (-> (d/empty-db db-schema/schema)
        (d/db-with [{:db/id 100 :db/ident :logseq.class/Page}
                    {:db/id 101 :db/ident :logseq.class/Tag}
                    {:db/id 102 :db/ident :logseq.class/Journal}
                    {:db/id 1 :block/uuid (u 1) :block/name "page-a" :block/title "Page A"}
                    {:db/id 2 :block/uuid (u 2) :block/title "Tag-only page" :block/tags [100]}
                    {:db/id 3 :block/uuid (u 3) :block/title "Journal" :block/tags [102 1]}
                    {:db/id 4 :block/uuid (u 4) :block/title "Other tag" :block/tags [1]}
                    {:db/id 5 :block/uuid (u 5) :block/name "built-in" :logseq.property/built-in? true}
                    {:db/id 6 :block/uuid (u 6) :block/name "not built-in" :logseq.property/built-in? false}
                    {:db/id 7 :block/title "no uuid" :block/name "no-uuid"}
                    {:db/id 8 :block/uuid (u 8) :block/order "a0"}
                    {:db/id 9 :block/uuid (u 9) :block/title "Block" :block/parent 1 :block/page 1 :block/order "a1"}
                    {:db/id 10 :block/uuid (u 10) :block/title "Orphan" :block/parent 7 :block/page 7 :block/order "a2"}
                    {:db/id 11 :block/uuid (u 11) :block/title "" :block/parent 9 :block/page 1 :block/order "a3"}
                    {:db/id 12 :block/uuid (u 12) :block/title "Class" :block/tags [101]
                     :block/parent 5 :block/order "a4"}]))))

(defn- generated-db
  "A random graph of n entities from seed: some without uuids, pages, blocks
  under random parents and pages (some without uuids, some themselves),
  tags, built-in flags."
  [seed n]
  (let [state (volatile! (bit-or seed 0))
        rand-int* (fn [k]
                    (vswap! state #(bit-or (+ (js/Math.imul % 1103515245) 12345) 0))
                    (mod (unsigned-bit-shift-right @state 8) k))
        chance? (fn [pct] (< (rand-int* 100) pct))
        eid #(+ 1 (rand-int* n))
        classes [100 101 102 103]]
    (-> (d/empty-db db-schema/schema)
        (d/db-with (concat
                    [{:db/id 100 :db/ident :logseq.class/Page}
                     {:db/id 101 :db/ident :logseq.class/Tag}
                     {:db/id 102 :db/ident :logseq.class/Journal}
                     {:db/id 103 :db/ident :logseq.class/Property}]
                    (for [i (range 1 (inc n))]
                      (cond-> {:db/id i}
                        (chance? 90) (assoc :block/uuid (uuid (str "00000000-0000-4000-8000-"
                                                                   (.padStart (str seed "0" i) 12 "0"))))
                        (chance? 25) (assoc :block/name (str "page " i))
                        (chance? 70) (assoc :block/title (str "title " (rand-int* 1000)))
                        (chance? 50) (assoc :block/page (eid))
                        (chance? 50) (assoc :block/parent (eid))
                        (chance? 50) (assoc :block/order (str "a" (rand-int* 50)))
                        (chance? 20) (assoc :block/tags [(nth classes (rand-int* 4))])
                        (chance? 10) (update :block/tags conj (eid))
                        (chance? 8) (assoc :logseq.property/built-in? (chance? 70)))))))))

(defn- repeated-attribute-db
  "edge-case-db plus datoms that bypass cardinality and uniqueness: an entity
  with 2 uuids, a second entity holding page-a's uuid, and an entity with 2
  titles and 2 parents whose uuids are equal (page-a and that second entity),
  so 2 of its datoms give the same checksum tuple."
  []
  (let [u #(uuid (str "00000000-0000-4000-8000-" (.padStart (str %) 12 "0")))]
    (d/init-db (concat (d/datoms (edge-case-db) :eavt)
                       [(d/datom 9 :block/title "Block, second title")
                        (d/datom 11 :block/uuid (u 99))
                        (d/datom 13 :block/uuid (u 1))
                        (d/datom 13 :block/page 1)
                        (d/datom 9 :block/parent 13)])
               db-schema/schema)))

(deftest recompute-checksum-matches-reference-test
  (testing "recompute-checksum equals the reference definition"
    (let [e2ee (fn [db] (d/db-with db [{:db/ident :logseq.kv/graph-rtc-e2ee? :kv/value true}]))
          {:keys [db-before db-after]} (load-rebased-retract-checksum-fixture)
          fixture-2 (load-parent-order-rebase-checksum-fixture)
          dbs (concat [(edge-case-db) (e2ee (edge-case-db)) (sample-db) (repeated-attribute-db)
                       db-before db-after (:db-before fixture-2) (:db-after fixture-2)]
                      (map #(generated-db % 80) (range 1 25))
                      (map #(e2ee (generated-db % 80)) (range 25 30)))]
      (doseq [[i db] (map-indexed vector dbs)]
        (is (= (reference-checksum db) (checksum/recompute-checksum db))
            (str "db " i)))))
  (testing "the value on a fixed graph does not move"
    (is (= "9d3658dc39402220" (checksum/recompute-checksum (edge-case-db))))))
