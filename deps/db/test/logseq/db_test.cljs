(ns logseq.db-test
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [datascript.storage :as ds-storage :refer [IStorage]]
            [logseq.db :as ldb]
            [logseq.db.common.entity-plus :as entity-plus]
            [logseq.db.frontend.validate :as db-validate]
            [logseq.db.test.helper :as db-test]))

(defrecord InMemoryStorage [*disk]
  IStorage
  (-store [_ addr+data-seq _delete-addrs]
    (doseq [[addr data] addr+data-seq]
      (vswap! *disk assoc addr data)))
  (-restore [_ addr]
    (get @*disk addr)))

(defn- make-storage []
  (->InMemoryStorage (volatile! {})))

;;; datoms
;;; - 1 <----+
;;;   - 2    |
;;;     - 3 -+
(comment
  ;; TODO: throw error or fix broken data when cycle detected
  (def broken-outliner-data-with-cycle
    [{:db/id 1
      :block/uuid #uuid"e538d319-48d4-4a6d-ae70-c03bb55b6fe4"
      :block/parent 3}
     {:db/id 2
      :block/uuid #uuid"c46664c0-ea45-4998-adf0-4c36486bb2e5"
      :block/parent 1}
     {:db/id 3
      :block/uuid #uuid"2b736ac4-fd49-4e04-b00f-48997d2c61a2"
      :block/parent 2}]))

(def class-parents-data
  [{:block/tags :logseq.class/Tag
    :block/title "x"
    :block/name "x"
    :block/uuid #uuid "6c353967-f79b-4785-b804-a39b81d72461"}
   {:block/tags :logseq.class/Tag
    :block/title "y"
    :block/name "y"
    :block/uuid #uuid "7008db08-ba0c-4aa9-afc6-7e4783e40a99"
    :logseq.property.class/extends [:block/uuid #uuid "6c353967-f79b-4785-b804-a39b81d72461"]}
   {:block/tags :logseq.class/Tag
    :block/title "z"
    :block/name "z"
    :block/uuid #uuid "d95f2912-a7af-41b9-8ed5-28861f7fc0be"
    :logseq.property.class/extends [:block/uuid #uuid "7008db08-ba0c-4aa9-afc6-7e4783e40a99"]}])

(deftest derived-block-properties-are-never-transacted
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "linked page"} :blocks [{:block/title "host"}]}])
        host (:db/id (db-test/find-block-by-content @conn "host"))
        page (:db/id (ldb/get-page @conn "linked page"))
        props {:block/tags #{:logseq.class/Page}}]
    (ldb/transact! conn [{:db/id host :block/properties props
                          :block/refs [{:db/id page :block/properties props}]}])
    (is (seq (d/datoms @conn :eavt host :block/refs page)))
    (is (empty? (d/datoms @conn :aevt :block/properties)))
    (doseq [tx-meta [nil {:skip-validate-db? true}]
            op [[:db/add host :block/properties props]
                [:db/cas host :block/properties nil []]
                {:db/id host :block/parent {:db/id page :block/properties []}}]]
      (let [before @conn]
        (is (thrown-with-msg? js/Error #"derived attribute"
                              (db-test/silence-stderr
                               (ldb/transact! conn [[:db/add host :block/title "changed"] op] tx-meta))))
        (is (identical? before @conn))))
    (d/transact! conn [[:db/add host :block/properties []]])
    (ldb/transact! conn [[:db/retract host :block/properties]])
    (is (empty? (d/datoms @conn :aevt :block/properties)))))

(deftest get-class-extends
  (let [conn (db-test/create-conn)]
    (d/transact! conn class-parents-data)
    (is (= #{"x" "y"}
           (->> (ldb/get-class-extends (ldb/get-page @conn "z"))
                (map :block/title)
                set)))))

(deftest get-case-page
  (let [conn (db-test/create-conn-with-blocks
              {:properties
               {:foo {:logseq.property/type :default}
                :Foo {:logseq.property/type :default}}
               :classes {:movie {} :Movie {}}})]
    ;; Case sensitive properties
    (is (= "foo" (:block/title (ldb/get-case-page @conn "foo"))))
    (is (= "Foo" (:block/title (ldb/get-case-page @conn "Foo"))))
    ;; Case sensitive classes
    (is (= "movie" (:block/title (ldb/get-case-page @conn "movie"))))
    (is (= "Movie" (:block/title (ldb/get-case-page @conn "Movie"))))))

(deftest get-case-page-prefers-ordinary-page-over-journal-title
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:build/journal 20241218}}
               {:page {:block/title "Dec 18th, 2024"}}])
        journal (ldb/get-journal-page-by-day @conn 20241218)
        page (ldb/get-case-page @conn "Dec 18th, 2024")]
    (is (ldb/journal? journal))
    (is (some? page))
    (is (not (ldb/journal? page)))
    (is (= (:db/id page) (:db/id (ldb/get-case-page @conn "Dec 18th, 2024")))
        "exact-title lookup skips journals so import cannot merge into them")
    (is (= (:db/id journal) (:db/id (ldb/get-page @conn "Dec 18th, 2024")))
        "get-page still resolves the journal by default name")))

(deftest get-journal-page-by-day
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:build/journal 20260410}}
                {:page {:build/journal 20260411}}]})]
    (is (= "Apr 10th, 2026"
           (:block/title (ldb/get-journal-page-by-day @conn 20260410))))
    (is (= "Apr 11th, 2026"
           (:block/title (ldb/get-journal-page-by-day @conn 20260411))))))

(deftest get-journal-page-by-day-skips-recycled-journal
  ;; A recycled journal is hidden, so it is not the day's journal: callers that
  ;; find none (create today's journal, resolve a [[date]] ref) create the day's
  ;; journal, which restores the recycled one.
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:build/journal 20260410}}
                {:page {:build/journal 20260411}}]})
        recycled-journal (ldb/get-journal-page-by-day @conn 20260410)]
    (d/transact! conn [{:db/id (:db/id recycled-journal)
                        :logseq.property/deleted-at 1}])
    (is (ldb/recycled? (d/entity @conn (:db/id recycled-journal))))
    (is (nil? (ldb/get-journal-page-by-day @conn 20260410))
        "A recycled journal is not found by its day")
    (is (= "Apr 11th, 2026"
           (:block/title (ldb/get-journal-page-by-day @conn 20260411)))
        "A live journal is still found")))

(deftest journal-title-without-title-format-uses-default-format
  ;; Reproduces https://github.com/logseq/db-test/issues/1168
  ;; A graph whose Journal class has no title-format (the property is missing on
  ;; one client) rendered every date reference as an empty [[]].
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:build/journal 20260410}}]})]
    (d/transact! conn [[:db/retract :logseq.class/Journal :logseq.property.journal/title-format]])
    (is (nil? (:logseq.property.journal/title-format (d/entity @conn :logseq.class/Journal)))
        "The Journal class has no title format")
    (let [journal (ldb/get-journal-page-by-day @conn 20260410)]
      (is (= "Apr 10th, 2026" (entity-plus/lookup-kv-then-entity journal :block/title))
          "The journal title falls back to the default format"))))

(defn- create-sibling-conn
  [middle-attrs]
  (let [conn (db-test/create-conn)]
    (d/transact! conn
                 [{:db/id -1
                   :block/title "page"
                   :block/name "page"}
                  {:db/id -2
                   :db/ident :user.property/p}
                  {:db/id -3
                   :block/title "ordinary before"
                   :block/parent -1
                   :block/order "a0"}
                  (merge
                   {:db/id -4
                    :block/title "property value"
                    :block/parent -1
                    :block/order "a1"}
                   middle-attrs)
                  {:db/id -5
                   :block/title "ordinary after"
                   :block/parent -1
                   :block/order "a2"}])
    conn))

(defn- block-by-title
  [db title]
  (d/entity db
            (d/q '[:find ?b .
                   :in $ ?title
                   :where [?b :block/title ?title]]
                 db title)))

(deftest ordinary-sibling-skips-created-from-property-children
  (let [conn (create-sibling-conn
              {:logseq.property/created-from-property -2})
        before (block-by-title @conn "ordinary before")
        after (block-by-title @conn "ordinary after")]
    (is (some? before))
    (is (some? after))
    (is (= (:db/id before) (:db/id (ldb/get-left-sibling after))))
    (is (= (:db/id after) (:db/id (ldb/get-right-sibling before))))))

(deftest ordinary-sibling-skips-closed-value-property-children
  (let [conn (create-sibling-conn
              {:block/closed-value-property -2})
        before (block-by-title @conn "ordinary before")
        after (block-by-title @conn "ordinary after")]
    (is (some? before))
    (is (some? after))
    (is (= (:db/id before) (:db/id (ldb/get-left-sibling after))))
    (is (= (:db/id after) (:db/id (ldb/get-right-sibling before))))))

(deftest closed-value-siblings-are-the-other-closed-values-of-its-property
  (let [values [["a" (random-uuid)] ["b" (random-uuid)] ["c" (random-uuid)]]
        conn (db-test/create-conn-with-blocks
              {:properties {:user.property/choice
                            {:logseq.property/type :default
                             :build/closed-values (mapv (fn [[title u]] {:value title :uuid u}) values)}}})
        [first-value middle-value last-value] (sort-by :block/order
                                                       (map (fn [[_ u]] (d/entity @conn [:block/uuid u])) values))]
    (is (= 3 (count (distinct (map :block/order [first-value middle-value last-value])))))
    (is (= (:db/id last-value) (:db/id (ldb/get-right-sibling middle-value))))
    (is (= (:db/id first-value) (:db/id (ldb/get-left-sibling middle-value))))
    (is (nil? (ldb/get-right-sibling last-value)))
    (is (nil? (ldb/get-left-sibling first-value)))))

(deftest page-exists
  (let [conn (db-test/create-conn-with-blocks
              {:properties
               {:foo {:logseq.property/type :default}
                :Foo {:logseq.property/type :default}}
               :classes {:movie {} :Movie {}}})]
    (is (= ["foo"]
           (map #(:block/title (d/entity @conn %)) (ldb/page-exists? @conn "foo" #{:logseq.class/Property})))
        "Property pages correctly found for given class")
    (is (= nil
           (ldb/page-exists? @conn "foo" #{:logseq.class/Tag}))
        "Property pages correctly not found for given class")
    (is (= ["movie"]
           (map #(:block/title (d/entity @conn %)) (ldb/page-exists? @conn "movie" #{:logseq.class/Tag})))
        "Class pages correctly found for given class")
    (is (= nil
           (ldb/page-exists? @conn "movie" #{:logseq.class/Property}))
        "Class pages correctly not found for given class")))

(deftest test-transact-with-multiple-tx-datoms
  (testing "last write wins with same tx"
    (let [conn (d/create-conn)]
      (d/transact! conn [[:db/add -1 :property :v1]])
      (let [tx (:max-tx @conn)]
        (ldb/transact! conn
                       [(d/datom 1 :property :v1 (inc tx) false)
                        (d/datom 1 :property :v1 (inc tx) true)]))
      (is (= :v1 (:property (d/entity @conn 1))))))
  (testing "last write wins with different tx"
    (let [conn (d/create-conn)]
      (d/transact! conn [[:db/add -1 :property :v1]])
      (let [tx (:max-tx @conn)]
        (ldb/transact! conn
                       [(d/datom 1 :property :v1 (inc tx) false)
                        (d/datom 1 :property :v1 (+ tx 2) true)]))
      (is (= :v1 (:property (d/entity @conn 1)))))))

(deftest test-batch-transact!
  (testing "DB validation should be running after the whole transaction"
    (let [conn (db-test/create-conn)]
      (testing "#Task shouldn't be converted to property"
        (is (thrown? js/Error
                     (with-out-str
                       (db-test/silence-stderr
                        (ldb/transact! conn [{:db/ident :logseq.class/Task
                                              :block/tags :logseq.class/Property}]))))))
      (ldb/batch-transact-with-temp-conn!
       conn
       {}
       (fn [temp-conn]
         (ldb/transact! temp-conn [{:db/ident :logseq.class/Task
                                    :block/tags :logseq.class/Property}])
         (ldb/transact! temp-conn [[:db/retract :logseq.class/Task :block/tags :logseq.class/Property]]))))))

(deftest batch-transact-with-temp-conn-preserves-retracts-test
  (testing "temp conn batch replays retractions instead of treating every datom as an add"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "page 1"}
                                     :blocks [{:block/title "old"}]}]})
          block (db-test/find-block-by-content @conn "old")
          block-id (:db/id block)]
      (ldb/batch-transact-with-temp-conn!
       conn
       {}
       (fn [temp-conn]
         (ldb/transact! temp-conn [[:db/retract [:block/uuid (:block/uuid block)] :block/title "old"]])
         (ldb/transact! temp-conn [[:db/add [:block/uuid (:block/uuid block)] :block/title "new"]])))
      (is (= "new" (:block/title (d/entity @conn block-id)))))))

(deftest batch-transact-with-temp-conn-preserves-cardinality-one-schema-test
  (testing "temp conn emits replacement retractions for cardinality-one attrs"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "page 1"}
                                     :blocks [{:block/title "old"}]}]})
          block (db-test/find-block-by-content @conn "old")
          block-id (:db/id block)]
      (ldb/transact! conn [[:db/add block-id :block/order "a0"]])
      (ldb/batch-transact-with-temp-conn!
       conn
       {}
         (fn [temp-conn]
           (ldb/transact! temp-conn [[:db/add [:block/uuid (:block/uuid block)] :block/order "a1"]])))
      (is (= "a1" (:block/order (d/entity @conn block-id)))))))

(deftest batch-transact-with-temp-conn-keeps-tx-ids-unique-test
  (testing "replaying multiple inner txs does not leave :max-tx behind datom txs"
    (let [conn (d/create-conn {})
          live-reports (atom [])]
      (d/transact! conn [{:db/id -1 :item/name "a"}])
      (d/listen! conn ::capture-batch-tx #(swap! live-reports conj %))
      (try
        (ldb/batch-transact-with-temp-conn!
         conn {}
         (fn [temp-conn _]
           (d/transact! temp-conn [{:db/id -1 :item/name "b"}])
           (d/transact! temp-conn [{:db/id -1 :item/name "c"}])))
        (finally
          (d/unlisten! conn ::capture-batch-tx)))
      (let [db @conn
            max-datom-tx (reduce max (map :tx (d/datoms db :eavt)))
            batch-txs (set (map :tx (:tx-data (first @live-reports))))]
        (is (= 1 (count @live-reports)))
        (is (= 1 (count batch-txs))
            "inner temp-conn txs collapse to one live tx id")
        (is (>= (:max-tx db) max-datom-tx))
        (is (= (:max-tx db) (first batch-txs)))
        (let [new-tx (:tx (first (:tx-data (d/transact! conn [{:db/id -1 :item/name "d"}]))))]
          (is (not-any? #(= new-tx (:tx %)) (d/datoms db :eavt))))))))

(deftest batch-transact-with-temp-conn-keeps-replaced-history-ref-test
  (testing "cardinality-one history ref replacement on temp conn does not delete the history entity"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Target block"}
                            {:block/title "Choice a"}
                            {:block/title "Choice b"}]}]})
          target-block (db-test/find-block-by-content @conn "Target block")
          choice-a (db-test/find-block-by-content @conn "Choice a")
          choice-b (db-test/find-block-by-content @conn "Choice b")
          history-uuid (random-uuid)
          now (js/Date.now)
          _ (d/transact! conn [{:block/uuid history-uuid
                                :block/created-at now
                                :block/updated-at now
                                :logseq.property.history/block (:db/id target-block)
                                :logseq.property.history/property (:db/id (d/entity @conn :logseq.property/status))
                                :logseq.property.history/ref-value (:db/id choice-a)}])
          history-id (:db/id (d/entity @conn [:block/uuid history-uuid]))]
      (ldb/batch-transact-with-temp-conn!
       conn {}
       (fn [temp-conn]
         (ldb/transact! temp-conn [[:db/add history-id :logseq.property.history/ref-value (:db/id choice-b)]])))
      (let [history (d/entity @conn history-id)]
        (is (some? history)
            "replacing a history ref must not retract the history entity")
        (is (= (:db/id choice-b)
               (:db/id (:logseq.property.history/ref-value history))))))))

(deftest batch-transact-with-temp-conn-preserves-temp-eids-test
  (testing "entities allocated on the temp conn keep the same eids on the live conn"
    (let [conn (d/create-conn {})
          _ (d/transact! conn [{:db/id -1 :item/name "a"}])
          max-eid-before (:max-eid @conn)
          temp-eid (atom nil)]
      (ldb/batch-transact-with-temp-conn!
       conn {}
       (fn [temp-conn _]
         (d/transact! temp-conn [{:db/id -1 :item/name "b"}])
         (reset! temp-eid (:max-eid @temp-conn))))
      (is (= @temp-eid (:max-eid @conn)))
      (is (= "b" (:item/name (d/entity @conn @temp-eid))))
      (is (> @temp-eid max-eid-before)))))

(deftest batch-transact-with-temp-conn-before-commit-can-abort-live-commit-test
  (testing "before-commit runs after temp work and before the live conn is modified"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "page 1"}
                                     :blocks [{:block/title "old"}]}]})
          block (db-test/find-block-by-content @conn "old")
          block-id (:db/id block)]
      (is (thrown? js/Error
                   (ldb/batch-transact-with-temp-conn!
                    conn
                    {}
                    (fn [temp-conn]
                      (ldb/transact! temp-conn [[:db/add [:block/uuid (:block/uuid block)] :block/title "new"]]))
                    {:before-commit #(throw (js/Error. "abort before commit"))})))
      (is (= "old" (:block/title (d/entity @conn block-id)))))))

(deftest validated-transact-retries-when-live-conn-changes-before-commit-test
  (testing "validated transact does not overwrite a concurrent live commit"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title "page 1"}
                                     :blocks [{:block/title "first"}
                                              {:block/title "second"}]}]})
          first-block (db-test/find-block-by-content @conn "first")
          second-block (db-test/find-block-by-content @conn "second")
          injected? (atom false)
          original-pipeline @ldb/*transact-pipeline-fn]
      (try
        (ldb/register-transact-pipeline-fn!
         (fn [tx-report]
           (when (and (not @injected?)
                      (some (fn [datom]
                              (and (= :block/title (:a datom))
                                   (= "first updated" (:v datom))))
                            (:tx-data tx-report)))
             (reset! injected? true)
             (ldb/transact! conn [[:db/add (:db/id second-block) :block/title "second updated"]]))
           tx-report))
        (ldb/transact! conn [[:db/add (:db/id first-block) :block/title "first updated"]])
        (is (= "first updated" (:block/title (d/entity @conn (:db/id first-block)))))
        (is (= "second updated" (:block/title (d/entity @conn (:db/id second-block)))))
        (finally
          (reset! ldb/*transact-pipeline-fn original-pipeline))))))

(deftest fix-db-transact-runs-pipeline-without-recursive-validation-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "page 1"}
                                   :blocks [{:block/title "before"}]}]})
        block (db-test/find-block-by-content @conn "before")
        block-id (:db/id block)
        original-pipeline @ldb/*transact-pipeline-fn]
    (try
      (ldb/register-transact-pipeline-fn!
       (fn [{:keys [db-before db-after tx-data tx-meta]}]
         (let [stamp-report (d/with db-after
                                    [{:db/id block-id
                                      :block/tx-id 42}])]
           (assoc stamp-report
                  :db-before db-before
                  :tx-data (concat tx-data (:tx-data stamp-report))
                  :tx-meta tx-meta))))
      (with-redefs [db-validate/validate-tx-report
                    (fn [& _]
                      (throw (js/Error. "Repair transactions must not recursively validate")))]
        (ldb/transact! conn
                       [{:db/id block-id
                         :block/title "after"}]
                       {:fix-db? true}))
      (is (= "after" (:block/title (d/entity @conn block-id))))
      (is (= 42 (:block/tx-id (d/entity @conn block-id)))
          "Repair transactions commit canonical data produced by the pipeline.")
      (finally
        (reset! ldb/*transact-pipeline-fn original-pipeline)))))

(deftest transact-new-graph-refs-skips-pipeline-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "page 1"}
                                   :blocks [{:block/title "before"}]}]})
        block (db-test/find-block-by-content @conn "before")
        block-id (:db/id block)
        pipeline-calls (atom 0)
        original-pipeline @ldb/*transact-pipeline-fn]
    (try
      (ldb/register-transact-pipeline-fn!
       (fn [tx-report]
         (swap! pipeline-calls inc)
         tx-report))
      (ldb/transact! conn
                     [{:db/id block-id
                       :block/title "after"}]
                     {:transact-new-graph-refs? true})
      (is (zero? @pipeline-calls)
          "Import finalize already wrote :block/refs; do not rebuild them in the pipeline.")
      (is (= "after" (:block/title (d/entity @conn block-id))))
      (finally
        (reset! ldb/*transact-pipeline-fn original-pipeline)))))

(deftest test-batch-transact-clears-stale-tx-tail-before-next-store-tail
  (let [block-uuid #uuid "00000001-2026-0421-0000-000000000000"
        schema  {:block/uuid {:db/unique :db.unique/identity}}
        storage (make-storage)
        conn    (d/create-conn schema {:storage storage})]
    ;; Valid history: unique value moves to another entity.
    (d/transact! conn [[:db/add 28446 :block/uuid block-uuid]])
    (ldb/batch-transact!
     conn
     {}
     (fn [batch-conn]
       (d/transact! batch-conn [[:db/retract 28446 :block/uuid block-uuid]])
       (d/transact! batch-conn [[:db/add 28447 :block/uuid block-uuid]])))
    ;; Next tx uses tail-only persistence.
    (d/transact! conn [[:db/add 1 :filler "x"]])
    (let [tail     (get @(:*disk storage) @#'ds-storage/tail-addr)
          stale?   (some (fn [[e a v _tx]]
                           (and (= 28446 e)
                                (= :block/uuid a)
                                (= block-uuid v)))
                         (apply concat tail))
          restored (d/restore-conn storage)]
      (is (nil? stale?)
          "stale pre-batch datoms should not leak into tail after batch-transact!")
      (is (= [28447]
             (mapv :e (d/datoms @restored :avet :block/uuid block-uuid)))))))

(deftest get-bidirectional-properties
  (testing "disabled by default"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:friend {:logseq.property/type :node
                                       :build/property-classes [:Person]}}
                 :classes {:Person {}
                           :Project {}}
                 :pages-and-blocks
                 [{:page {:block/title "Alice"
                          :build/tags [:Person]
                          :build/properties {:friend [:build/page {:block/title "Bob"}]}}}
                  {:page {:block/title "Bob"}}
                  {:page {:block/title "Charlie"
                          :build/tags [:Project]
                          :build/properties {:friend [:build/page {:block/title "Bob"}]}}}]})
          target (db-test/find-page-by-title @conn "Bob")]
      (is (empty? (ldb/get-bidirectional-properties @conn (:db/id target))))))

  (testing "enabled per class"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:friend {:logseq.property/type :node
                                       :build/property-classes [:Person]}}
                 :classes {:Person {:build/properties {:logseq.property.class/enable-bidirectional? true}}
                           :Project {}}
                 :pages-and-blocks
                 [{:page {:block/title "Alice"
                          :build/tags [:Person]
                          :build/properties {:friend [:build/page {:block/title "Bob"}]}}}
                  {:page {:block/title "Bob"}}
                  {:page {:block/title "Charlie"
                          :build/tags [:Project]
                          :build/properties {:friend [:build/page {:block/title "Bob"}]}}}]})
          target (db-test/find-page-by-title @conn "Bob")
          results (ldb/get-bidirectional-properties @conn (:db/id target))]
      (is (= 1 (count results)))
      (is (= "People" (:title (first results))))
      (is (= ["Alice"]
             (map :block/title (:entities (first results))))))))

(deftest get-all-pages-excludes-nested-pages-under-recycled-parent
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "page1"}
                 :blocks [{:block/title "page2"
                           :block/name "page2"
                           :build/tags [:logseq.class/Page]}]}
                {:page {:block/title "keep"}}]})
        page1 (db-test/find-page-by-title @conn "page1")
        titles (fn [db]
                 (->> (ldb/get-all-pages db)
                      (map :block/title)
                      set))]
    (is (contains? (titles @conn) "page2"))
    (d/transact! conn [{:db/id (:db/id page1)
                        :logseq.property/deleted-at 1}])
    (let [after (titles @conn)]
      (is (contains? after "keep"))
      (is (not (contains? after "page1")))
      (is (not (contains? after "page2"))
          "ldb/get-all-pages must hide nested pages under a recycled parent."))))

(deftest get-bidirectional-properties-ignores-recycled-entities
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:friend {:logseq.property/type :node
                                     :build/property-classes [:Person]}}
               :classes {:Person {:build/properties {:logseq.property.class/enable-bidirectional? true}}}
               :pages-and-blocks
               [{:page {:block/title "Alice"
                        :build/tags [:Person]
                        :build/properties {:friend [:build/page {:block/title "Bob"}]}}}
                {:page {:block/title "Bob"}}]})
        alice (db-test/find-page-by-title @conn "Alice")
        target (db-test/find-page-by-title @conn "Bob")]
    (d/transact! conn [{:db/id (:db/id alice)
                        :logseq.property/deleted-at 1}])
    (is (empty? (ldb/get-bidirectional-properties @conn (:db/id target))))))

(defn- bidirectional-perf-conn
  [n property-titles]
  (let [target-page {:page {:block/title "Target"}}
        properties (into {}
                         (map (fn [property-title]
                                [property-title {:logseq.property/type :node
                                                 :build/property-classes [:Person]}]))
                         property-titles)
        person-properties (into {}
                                (map (fn [property-title]
                                       [property-title [:build/page {:block/title "Target"}]]))
                                property-titles)
        pages (vec (concat [target-page]
                           (map (fn [i]
                                  {:page {:block/title (str "Person " i)
                                          :build/tags [:Person]
                                          :build/properties person-properties}})
                                (range n))))]
    (db-test/create-conn-with-blocks
     {:properties properties
      :classes {:Person {:build/properties {:logseq.property.class/enable-bidirectional? true}}}
      :pages-and-blocks pages})))

(deftest ^:long get-bidirectional-properties-performance-single-property
  (testing "attribute lookups scale with unique properties, not entities"
    (let [conn (bidirectional-perf-conn 400 [:friend])
          target-id (:db/id (db-test/find-page-by-title @conn "Target"))
          original-entity d/entity
          attr-lookups (atom 0)
          results (with-redefs [d/entity (fn [db eid]
                                           (when (keyword? eid)
                                             (swap! attr-lookups inc))
                                           (original-entity db eid))]
                    (ldb/get-bidirectional-properties @conn target-id))]
      (is (= 1 (count results)))
      (is (= 400 (count (:entities (first results)))))
      (is (<= @attr-lookups 8)
          (str "expected bounded attr lookups, got " @attr-lookups)))))

(deftest ^:long get-bidirectional-properties-performance-multi-property
  (testing "attribute lookups stay bounded with multiple matching properties"
    (let [conn (bidirectional-perf-conn 300 [:friend :colleague])
          target-id (:db/id (db-test/find-page-by-title @conn "Target"))
          original-entity d/entity
          attr-lookups (atom 0)
          results (with-redefs [d/entity (fn [db eid]
                                           (when (keyword? eid)
                                             (swap! attr-lookups inc))
                                           (original-entity db eid))]
                    (ldb/get-bidirectional-properties @conn target-id))]
      (is (= 1 (count results)))
      (is (= 300 (count (:entities (first results)))))
      (is (<= @attr-lookups 12)
          (str "expected bounded attr lookups, got " @attr-lookups)))))

(deftest sort-page-random-blocks
  (testing "non-consecutive blocks are sorted in page preorder"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks [{:block/title "b1"
                             :build/children [{:block/title "b1-1"}
                                              {:block/title "b1-2"}]}
                            {:block/title "b2"}
                            {:block/title "b3"
                             :build/children [{:block/title "b3-1"}]}]}]})
          pick (fn [title] (db-test/find-block-by-content @conn title))
          shuffled [(pick "b3-1") (pick "b2") (pick "b1-2") (pick "b1")]]
      (is (= ["b1" "b1-2" "b2" "b3-1"]
             (map :block/title (ldb/sort-page-random-blocks @conn shuffled))))))

  (testing "sorting a few blocks doesn't traverse the whole page"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "page 1"}
                   :blocks (mapv (fn [i] {:block/title (str "b" i)})
                                 (range 2000))}]})
          picks (map #(db-test/find-block-by-content @conn (str "b" %))
                     [7 1000 1999])
          sort-by-order-calls (atom 0)
          original-sort-by-order ldb/sort-by-order
          sorted (with-redefs [ldb/sort-by-order
                               (fn [blocks]
                                 (swap! sort-by-order-calls inc)
                                 (original-sort-by-order blocks))]
                   (ldb/sort-page-random-blocks @conn picks))]
      (is (= ["b7" "b1000" "b1999"] (map :block/title sorted)))
      (is (<= @sort-by-order-calls (count picks))
          (str "expected sibling sorts bounded by the selected blocks, got "
               @sort-by-order-calls)))))
