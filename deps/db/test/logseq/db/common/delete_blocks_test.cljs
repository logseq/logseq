(ns logseq.db.common.delete-blocks-test
  (:require [cljs.test :refer [deftest is testing]]
            [clojure.string :as string]
            [datascript.core :as d]
            [logseq.common.util :as common-util]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.db :as ldb]
            [logseq.db.common.delete-blocks :as delete-blocks]
            [logseq.db.common.reference :as db-reference]
            [logseq.db.test.helper :as db-test]))

(defn- stored-title
  [db eid]
  (:v (first (d/datoms db :eavt eid :block/title))))

(defn- ref-ids
  [entity]
  (set (map :db/id (:block/refs entity))))

(defn- linked-ref-ids
  [db page]
  (set (map :db/id (:ref-blocks (db-reference/get-linked-references db (:db/id page))))))

(defn- unlinked-ref-ids
  [db page]
  (set (map :db/id (or (db-reference/get-unlinked-references db (:db/id page)) []))))

(deftest delete-blocks-removes-reactions
  (testing "reactions targeting deleted blocks are retracted"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Block"}]}]})
          block (db-test/find-block-by-content @conn "Block")
          now (common-util/time-ms)
          reaction {:block/uuid (random-uuid)
                    :block/created-at now
                    :block/updated-at now
                    :logseq.property.reaction/emoji-id "+1"
                    :logseq.property.reaction/target (:db/id block)}
          _ (d/transact! conn [reaction])
          reaction-entity (first (:logseq.property.reaction/_target (d/entity @conn (:db/id block))))
          retracts [[:db/retractEntity (:db/id block)]]
          extra (delete-blocks/update-refs-history @conn retracts {})]
      (d/transact! conn (concat retracts extra))
      (is (nil? (d/entity @conn (:db/id reaction-entity)))))))

(deftest delete-blocks-expands-property-value-children
  (testing "delete-blocks retracts generated property value children"
    (let [property-value-uuid (random-uuid)
          conn (db-test/create-conn-with-blocks
                {:properties {:user.property/cli-http-prop {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Parent"
                             :build/properties
                             {:user.property/cli-http-prop
                              {:build/property-value :block
                               :block/title "Property value"
                               :block/uuid property-value-uuid
                               :build/keep-uuid? true}}}]}]})
          parent (db-test/find-block-by-content @conn "Parent")
          property-value (d/entity @conn [:block/uuid property-value-uuid])
          txs [[:db/retractEntity (:db/id parent)]]
          expanded (delete-blocks/expand-delete-blocks-tx @conn txs {:outliner-op :delete-blocks})]
      (is (= (:db/id parent) (:db/id (:block/parent property-value))))
      (is (some #(= [:db/retractEntity (:db/id property-value)] %) expanded)))))

(deftest delete-blocks-keeps-children-moved-out-in-same-tx
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Page"}
                 :blocks [{:block/title "Prev"}
                          {:block/title "Merged"
                           :build/children [{:block/title "Moved"
                                             :build/children [{:block/title "Grandchild"}]}]}]}]})
        id-of #(:db/id (db-test/find-block-by-content @conn %))
        [prev merged moved grandchild] (map id-of ["Prev" "Merged" "Moved" "Grandchild"])
        retracted-ids (fn [txs]
                        (->> (delete-blocks/expand-delete-blocks-tx @conn txs {:outliner-op :delete-blocks})
                             (keep (fn [tx]
                                     (when (and (vector? tx) (= :db/retractEntity (first tx)))
                                       (second tx))))
                             set))]
    (testing "merging a block into its previous sibling keeps the children it moves there"
      (is (= #{merged}
             (retracted-ids [[:db/add moved :block/parent prev]
                             [:db/retractEntity merged]]))))
    (testing "a child only stamped by the delete tx is still deleted with its subtree"
      (is (= #{merged moved grandchild}
             (retracted-ids [[:db/add moved :block/updated-at 1]
                             [:db/retractEntity merged]]))))))

(deftest delete-blocks-removes-history-with-ref-value
  (testing "property history entries referencing a deleted block are retracted"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Target block"}
                            {:block/title "Choice value"}]}]})
          target-block (db-test/find-block-by-content @conn "Target block")
          choice-value-block (db-test/find-block-by-content @conn "Choice value")
          history-uuid (random-uuid)
          now (common-util/time-ms)
          _ (d/transact! conn [{:block/uuid history-uuid
                                :block/created-at now
                                :block/updated-at now
                                :logseq.property.history/block (:db/id target-block)
                                :logseq.property.history/property (:db/id (d/entity @conn :logseq.property/status))
                                :logseq.property.history/ref-value (:db/id choice-value-block)}])
          history-entity (d/entity @conn [:block/uuid history-uuid])
          retracts [[:db/retractEntity (:db/id choice-value-block)]]
          extra (delete-blocks/update-refs-history @conn retracts {})]
      (d/transact! conn (concat retracts extra))
      (is (nil? (d/entity @conn (:db/id history-entity)))))))

(deftest property-history-block-updates-are-kept
  (testing "history block updates do not delete the history entity"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Target block"}
                            {:block/title "Choice value"}]}]})
          target-block (db-test/find-block-by-content @conn "Target block")
          choice-value-block (db-test/find-block-by-content @conn "Choice value")
          history-uuid (random-uuid)
          now (common-util/time-ms)
          _ (d/transact! conn [{:block/uuid history-uuid
                                :block/title "History entry"
                                :block/page (:db/id (:block/page target-block))
                                :block/parent (:db/id (:block/page target-block))
                                :block/order "a0"
                                :block/created-at now
                                :block/updated-at now
                                :logseq.property.history/block (:db/id target-block)
                                :logseq.property.history/property (:db/id (d/entity @conn :logseq.property/status))
                                :logseq.property.history/ref-value (:db/id choice-value-block)}])
          history-entity (d/entity @conn [:block/uuid history-uuid])
          txs [[:db/retract (:db/id history-entity) :block/title "History entry"]
               [:db/add (:db/id history-entity) :block/title "Updated history entry"]
               [:db/retract (:db/id history-entity) :block/parent (:db/id (:block/page history-entity))]
               [:db/add (:db/id history-entity) :block/parent (:db/id target-block)]
               [:db/retract (:db/id history-entity) :block/order "a0"]
               [:db/add (:db/id history-entity) :block/order "b0"]]
          extra (delete-blocks/update-refs-history @conn txs {})]
      (d/transact! conn (concat txs extra))
      (let [updated-history (d/entity @conn (:db/id history-entity))]
        (is (= {:block/title "Updated history entry"
                :block/parent (:db/id target-block)
                :block/order "b0"}
               {:block/title (:block/title updated-history)
                :block/parent (:db/id (:block/parent updated-history))
                :block/order (:block/order updated-history)}))))))

(deftest remote-delete-blocks-removes-history-when-owner-ref-retracted
  (testing "remote delete-blocks datoms fully retract property history blocks"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Target block"}
                            {:block/title "Choice value"}]}]})
          target-block (db-test/find-block-by-content @conn "Target block")
          choice-value-block (db-test/find-block-by-content @conn "Choice value")
          history-uuid (random-uuid)
          now (common-util/time-ms)
          _ (d/transact! conn [{:block/uuid history-uuid
                                :block/created-at now
                                :block/updated-at now
                                :logseq.property.history/block (:db/id target-block)
                                :logseq.property.history/property (:db/id (d/entity @conn :logseq.property/status))
                                :logseq.property.history/ref-value (:db/id choice-value-block)}])
          history-entity (d/entity @conn [:block/uuid history-uuid])
          txs [[:db/retract (:db/id history-entity) :logseq.property.history/block (:db/id target-block)]]
          extra (delete-blocks/update-refs-history @conn txs {:outliner-op :delete-blocks})]
      (d/transact! conn (concat txs extra))
      (is (nil? (d/entity @conn (:db/id history-entity)))))))

(deftest delete-blocks-removes-new-history-for-deleted-block
  (testing "history blocks created in the same tx as their deleted owner are retracted"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Target block"}
                            {:block/title "Choice value"}]}]})
          target-block (db-test/find-block-by-content @conn "Target block")
          choice-value-block (db-test/find-block-by-content @conn "Choice value")
          history-uuid (random-uuid)
          now (common-util/time-ms)
          txs [{:block/uuid history-uuid
                :block/created-at now
                :block/updated-at now
                :logseq.property.history/block (:db/id target-block)
                :logseq.property.history/property (:db/id (d/entity @conn :logseq.property/status))
                :logseq.property.history/ref-value (:db/id choice-value-block)}
               [:db/retractEntity (:db/id target-block)]]
          extra (delete-blocks/update-refs-history @conn txs {:outliner-op :delete-blocks})]
      (d/transact! conn (concat txs extra))
      (is (nil? (d/entity @conn [:block/uuid history-uuid]))))))

(deftest remote-delete-blocks-removes-new-normalized-history-when-owner-ref-retracted
  (testing "remote normalized delete-blocks datoms fully retract new property history blocks"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Target block"}
                            {:block/title "Choice value"}]}]})
          target-block (db-test/find-block-by-content @conn "Target block")
          choice-value-block (db-test/find-block-by-content @conn "Choice value")
          history-uuid (random-uuid)
          history-eid 1000000
          now (common-util/time-ms)
          txs [[:db/add history-eid :block/uuid history-uuid]
               [:db/add history-eid :block/created-at now]
               [:db/add history-eid :block/updated-at now]
               [:db/add history-eid :logseq.property.history/block (:db/id target-block)]
               [:db/add history-eid :logseq.property.history/property (:db/id (d/entity @conn :logseq.property/status))]
               [:db/add history-eid :logseq.property.history/ref-value (:db/id choice-value-block)]
               [:db/retract history-eid :logseq.property.history/block (:db/id target-block)]]
          extra (delete-blocks/update-refs-history @conn txs {:outliner-op :delete-blocks})]
      (d/transact! conn (concat txs extra))
      (is (nil? (d/entity @conn [:block/uuid history-uuid]))))))

(deftest delete-page-removes-history-with-ref-value
  (testing "deleting a page retracts property history entries that referenced that page"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Journal"}
                   :blocks [{:block/title "b1"}]}
                  {:page {:block/title "Page to delete"}}]})
          block (db-test/find-block-by-content @conn "b1")
          page (db-test/find-page-by-title @conn "Page to delete")
          history-uuid (random-uuid)
          now (common-util/time-ms)
          _ (d/transact! conn [{:block/uuid history-uuid
                                :block/created-at now
                                :block/updated-at now
                                :logseq.property.history/block (:db/id block)
                                :logseq.property.history/property (:db/id (d/entity @conn :logseq.property/status))
                                :logseq.property.history/ref-value (:db/id page)}])
          history-entity (d/entity @conn [:block/uuid history-uuid])]
      (ldb/transact! conn [[:db/retractEntity (:db/id page)]])
      (is (nil? (d/entity @conn (:db/id history-entity)))))))

(deftest delete-property-removes-history-for-property
  (testing "property history entries for a deleted property are retracted"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Target block"}]}]
                 :properties {:obsolete {:logseq.property/type :string}}})
          block (db-test/find-block-by-content @conn "Target block")
          property (d/entity @conn :user.property/obsolete)
          history-uuid (random-uuid)
          now (common-util/time-ms)
          _ (d/transact! conn [{:block/uuid history-uuid
                                :block/created-at now
                                :block/updated-at now
                                :logseq.property.history/block (:db/id block)
                                :logseq.property.history/property (:db/id property)
                                :logseq.property.history/scalar-value "old"}])
          history-entity (d/entity @conn [:block/uuid history-uuid])
          retracts [[:db/retractEntity (:db/id property)]]
          extra (delete-blocks/update-refs-history @conn retracts {})]
      (d/transact! conn (concat retracts extra))
      (is (nil? (d/entity @conn (:db/id history-entity)))))))

(deftest delete-blocks-removes-history-for-corresponding-views
  (testing "property history entries attached to a deleted block's view are retracted"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Target block"}]}]})
          target-block (db-test/find-block-by-content @conn "Target block")
          view-uuid (random-uuid)
          target-history-uuid (random-uuid)
          view-history-uuid (random-uuid)
          now (common-util/time-ms)
          _ (d/transact! conn [{:block/uuid view-uuid
                                :block/title "Target view"
                                :block/created-at now
                                :block/updated-at now
                                :logseq.property/view-for (:db/id target-block)
                                :logseq.property.view/type :logseq.property.view/type.table
                                :logseq.property.view/feature-type :linked-references}
                               {:block/uuid target-history-uuid
                                :block/created-at now
                                :block/updated-at now
                                :logseq.property.history/block (:db/id target-block)
                                :logseq.property.history/property (:db/id (d/entity @conn :logseq.property/status))
                                :logseq.property.history/scalar-value "Todo"}
                               {:block/uuid view-history-uuid
                                :block/created-at now
                                :block/updated-at now
                                :logseq.property.history/block [:block/uuid view-uuid]
                                :logseq.property.history/property (:db/id (d/entity @conn :logseq.property/status))
                                :logseq.property.history/scalar-value "List"}])]
      (ldb/transact! conn [[:db/retractEntity (:db/id target-block)]])
      (is (nil? (d/entity @conn [:block/uuid view-uuid])))
      (is (nil? (d/entity @conn [:block/uuid target-history-uuid])))
      (is (nil? (d/entity @conn [:block/uuid view-history-uuid]))))))

(deftest delete-blocks-does-not-rewrite-title-for-deleted-view
  (testing "reference title rewrite should skip generated views deleted by the same cleanup"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Asset target"}]}]})
          target-block (db-test/find-block-by-content @conn "Asset target")
          page (:block/page target-block)
          view-uuid (random-uuid)
          now (common-util/time-ms)
          _ (d/transact! conn [{:block/uuid view-uuid
                                :block/title "Unlinked references"
                                :block/raw-title "Unlinked references"
                                :block/created-at now
                                :block/updated-at now
                                :block/page (:db/id page)
                                :block/parent (:db/id page)
                                :block/order "cD66"
                                :block/refs (:db/id target-block)
                                :logseq.property/view-for (:db/id target-block)
                                :logseq.property.view/type :logseq.property.view/type.list
                                :logseq.property.view/feature-type :unlinked-references}])
          view (d/entity @conn [:block/uuid view-uuid])
          retracts [[:db/retractEntity (:db/id target-block)]]
          extra (delete-blocks/update-refs-history @conn retracts {})]
      (is (some #(= [:db/retractEntity (:db/id view)] %) extra))
      (is (not-any? #(= [:db/add (:db/id view) :block/title "Unlinked references"] %) extra)))))

(deftest delete-block-keeps-page-ref-index
  (testing "deleting a block whose title is a page ref reindexes that page on remaining references"
    (let [a-uuid (random-uuid)
          b-uuid (random-uuid)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Journal"}
                   :blocks [{:block/title "A [[LabTarget]]"
                             :block/uuid a-uuid
                             :build/keep-uuid? true}
                            {:block/title (str "B ref " (page-ref/->page-ref a-uuid))
                             :block/uuid b-uuid
                             :build/keep-uuid? true
                             :block/refs [{:block/uuid a-uuid}]}
                            {:block/title (str "C ref " (page-ref/->page-ref b-uuid))
                             :block/refs [{:block/uuid b-uuid}]}]}
                  {:page {:block/title "LabTarget"}}]})
          a (d/entity @conn [:block/uuid a-uuid])
          b (d/entity @conn [:block/uuid b-uuid])
          c (db-test/find-block-by-content @conn #"^C ref")
          lab (db-test/find-page-by-title @conn "LabTarget")
          retracts [[:db/retractEntity (:db/id a)]]
          extra (delete-blocks/update-refs-history @conn retracts {})]
      (is (contains? (ref-ids a) (:db/id lab)))
      (is (contains? (linked-ref-ids @conn lab) (:db/id a)))
      (is (some (fn [tx]
                  (and (= :db/add (first tx))
                       (= (:db/id b) (second tx))
                       (= :block/title (nth tx 2))
                       (string/includes? (nth tx 3) (str (:block/uuid lab)))
                       (not (string/includes? (nth tx 3) "LabTarget"))))
                extra)
          "Rewritten title keeps the page as an id ref")
      (is (some #{[:db/add (:db/id b) :block/refs (:db/id lab)]} extra)
          "Rewritten title adds :block/refs to the page")
      (ldb/transact! conn retracts)
      (let [b' (d/entity @conn (:db/id b))
            c' (d/entity @conn (:db/id c))
            stored (stored-title @conn (:db/id b'))]
        (is (nil? (d/entity @conn [:block/uuid a-uuid])))
        (is (string/includes? stored (str (:block/uuid lab))))
        (is (not (string/includes? stored "LabTarget")))
        (is (contains? (ref-ids b') (:db/id lab)))
        (is (not (contains? (ref-ids b') (:db/id a))))
        (is (contains? (ref-ids c') (:db/id b)))
        (is (contains? (linked-ref-ids @conn lab) (:db/id b')))
        (is (not (contains? (unlinked-ref-ids @conn lab) (:db/id b'))))))))

(deftest delete-block-leaves-file-graph-examples-alone
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Source"}
                :blocks [{:block/title "target"} {:block/title "owner"}]}
               {:page {:block/title "Example"}}])
        target (db-test/find-block-by-content @conn "target")
        owner (db-test/find-block-by-content @conn "owner")
        example (db-test/find-page-by-title @conn "Example")
        literals (str " `((" (:block/uuid target) "))` and `((" (:block/uuid example) "))`")]
    (d/transact! conn [{:db/id (:db/id owner)
                        :block/title (str (page-ref/->page-ref (:block/uuid target)) literals)
                        :block/refs (:db/id target)}])
    (ldb/transact! conn [[:db/retractEntity (:db/id target)]])
    (let [updated (d/entity @conn (:db/id owner))]
      (is (= (str "target" literals) (stored-title @conn (:db/id owner))))
      (is (empty? (ref-ids updated))))))

(deftest delete-block-does-not-index-self-ref
  (testing "mutual block refs do not become a self :block/refs after one side is deleted"
    (let [a-uuid (random-uuid)
          b-uuid (random-uuid)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Journal"}
                   :blocks [{:block/title (str "A " (page-ref/->page-ref b-uuid))
                             :block/uuid a-uuid
                             :build/keep-uuid? true
                             :block/refs [{:block/uuid b-uuid}]}
                            {:block/title (str "B " (page-ref/->page-ref a-uuid))
                             :block/uuid b-uuid
                             :build/keep-uuid? true
                             :block/refs [{:block/uuid a-uuid}]}]}]})
          a (d/entity @conn [:block/uuid a-uuid])
          b (d/entity @conn [:block/uuid b-uuid])
          retracts [[:db/retractEntity (:db/id a)]]
          extra (delete-blocks/update-refs-history @conn retracts {})]
      (is (not-any? #{[:db/add (:db/id b) :block/refs (:db/id b)]} extra))
      (ldb/transact! conn retracts)
      (is (not (contains? (ref-ids (d/entity @conn (:db/id b))) (:db/id b)))))))

(deftest delete-page-unwraps-copied-page-refs
  (testing "copied titles do not keep id refs to a page retracted in the same tx"
    (let [child-uuid (random-uuid)
          outside-uuid (random-uuid)
          topics-uuid (random-uuid)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Journal"}
                   :blocks [{:block/title "outside"
                             :block/uuid outside-uuid
                             :build/keep-uuid? true}]}
                  {:page {:block/title "Topics"
                          :block/uuid topics-uuid
                          :build/keep-uuid? true}
                   :blocks [{:block/title (str "See " (page-ref/->page-ref topics-uuid))
                             :block/uuid child-uuid
                             :build/keep-uuid? true
                             :block/refs [{:block/uuid topics-uuid}]}]}]})
          child (d/entity @conn [:block/uuid child-uuid])
          outside (d/entity @conn [:block/uuid outside-uuid])
          topics (d/entity @conn [:block/uuid topics-uuid])
          _ (d/transact! conn [{:db/id (:db/id outside)
                                :block/title (str "ref " (page-ref/->page-ref child-uuid))
                                :block/refs (:db/id child)}])
          retracts [[:db/retractEntity (:db/id child)]
                    [:db/retractEntity (:db/id topics)]]
          extra (delete-blocks/update-refs-history @conn retracts {})]
      (is (some (fn [tx]
                  (and (= :db/add (first tx))
                       (= (:db/id outside) (second tx))
                       (= :block/title (nth tx 2))
                       (string/includes? (nth tx 3) "Topics")
                       (not (string/includes? (nth tx 3) (str (:block/uuid topics))))))
                extra))
      (is (not-any? #{[:db/add (:db/id outside) :block/refs (:db/id topics)]} extra))
      (ldb/transact! conn retracts)
      (let [outside' (d/entity @conn (:db/id outside))
            stored (stored-title @conn (:db/id outside'))]
        (is (nil? (d/entity @conn (:db/id topics))))
        (is (string/includes? stored "Topics"))
        (is (not (string/includes? stored (str (:block/uuid topics)))))
        (is (not (contains? (ref-ids outside') (:db/id topics))))))))

(deftest delete-blocks-does-not-rewrite-title-for-deleted-history
  (testing "reference title rewrite should skip history entities deleted by the same cleanup"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Page"}
                   :blocks [{:block/title "Target block"}]}]})
          target-block (db-test/find-block-by-content @conn "Target block")
          page (:block/page target-block)
          history-uuid (random-uuid)
          now (common-util/time-ms)
          _ (d/transact! conn [{:block/uuid history-uuid
                                :block/title "History entry"
                                :block/raw-title "History entry"
                                :block/created-at now
                                :block/updated-at now
                                :block/page (:db/id page)
                                :block/parent (:db/id page)
                                :block/order "a0"
                                :block/refs (:db/id target-block)
                                :logseq.property.history/block (:db/id target-block)
                                :logseq.property.history/property (:db/id (d/entity @conn :logseq.property/status))
                                :logseq.property.history/scalar-value "Todo"}])
          history (d/entity @conn [:block/uuid history-uuid])
          retracts [[:db/retractEntity (:db/id target-block)]]
          extra (delete-blocks/update-refs-history @conn retracts {})]
      (is (some #(= [:db/retractEntity (:db/id history)] %) extra))
      (is (not-any? #(= [:db/add (:db/id history) :block/title "History entry"] %) extra)))))
