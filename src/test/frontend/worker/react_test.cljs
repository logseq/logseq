(ns frontend.worker.react-test
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [frontend.worker.react :as worker-react]
            [logseq.db.common.order :as db-order]
            [logseq.db.test.helper :as db-test]))

(deftest affected-keys-block-reactions
  (testing "reaction transactions affect block-reactions query key"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "Test"}
                  :blocks [{:block/title "Block"}]}])
          block (db-test/find-block-by-content @conn "Block")
          target-id (:db/id block)
          tx-report (d/transact! conn
                                 [{:block/uuid (random-uuid)
                                   :block/created-at 1
                                   :block/updated-at 1
                                   :logseq.property.reaction/emoji-id "+1"
                                   :logseq.property.reaction/target target-id}])
          affected (worker-react/get-affected-queries-keys tx-report)]
      (is (some #{[:frontend.worker.react/block-reactions target-id]} affected)))))

(deftest affected-keys-order-list-type
  (testing "changing order list type affects block query key"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "Test"}
                  :blocks [{:block/title "Block"
                            :build/properties {:logseq.property/order-list-type "number"}}]}])
          block (db-test/find-block-by-content @conn "Block")
          target-id (:db/id block)
          tx-report (d/transact! conn
                                 [[:db/retract target-id :logseq.property/order-list-type
                                   (:db/id (:logseq.property/order-list-type block))]])
          affected (worker-react/get-affected-queries-keys tx-report)]
      (is (some #{[:frontend.worker.react/block target-id]} affected)))))

(deftest affected-keys-order-list-right-siblings
  (testing "inserting a block before ordered-list siblings affects their block query keys"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "Test"}
                  :blocks [{:block/title "Block 1"
                            :build/properties {:logseq.property/order-list-type "number"}}
                           {:block/title "Block 2"
                            :build/properties {:logseq.property/order-list-type "number"}}
                           {:block/title "Block 3"
                            :build/properties {:logseq.property/order-list-type "number"}}]}])
          block-1 (db-test/find-block-by-content @conn "Block 1")
          block-2 (db-test/find-block-by-content @conn "Block 2")
          block-3 (db-test/find-block-by-content @conn "Block 3")
          tx-report (d/transact! conn
                                 [{:block/uuid (random-uuid)
                                   :block/title "Inserted"
                                   :block/page (:db/id (:block/page block-1))
                                   :block/parent (:db/id (:block/parent block-1))
                                   :block/order (db-order/gen-key (:block/order block-1)
                                                                  (:block/order block-2))
                                   :block/created-at 1
                                   :block/updated-at 1}])
          affected (worker-react/get-affected-queries-keys tx-report)]
      (is (some #{[:frontend.worker.react/block (:db/id block-2)]} affected))
      (is (some #{[:frontend.worker.react/block (:db/id block-3)]} affected)))))

;; This proves how often the siblings are looked up, not how fast: speed is
;; frontend.worker.react-bench's (`bb dev:benchmark`), not a wall-clock unit assert.
(deftest affected-keys-bulk-insert-does-not-recompute-right-siblings-per-block
  (testing "bulk inserts look up the siblings once per sibling group, not once per block"
    (let [block-count 300
          conn (db-test/create-conn-with-blocks
                [{:page {:block/title "Bulk insert"}}])
          page (db-test/find-page-by-title @conn "Bulk insert")
          tx-report (d/transact! conn
                                 (mapv (fn [idx]
                                         {:block/uuid (random-uuid)
                                          :block/title (str "Inserted " idx)
                                          :block/page (:db/id page)
                                          :block/parent (:db/id page)
                                          :block/order (str "a" idx)
                                          :block/created-at 1
                                          :block/updated-at 1})
                                       (range block-count)))
          sibling-lookups (atom 0)
          sibling-entities @#'worker-react/sibling-entities
          affected (with-redefs [worker-react/sibling-entities (fn [block]
                                                                 (swap! sibling-lookups inc)
                                                                 (sibling-entities block))]
                     (doall (worker-react/get-affected-queries-keys tx-report)))
          ;; affected-right-order-list-sibling-keys-for groups the touched
          ;; blocks by parent (sibling-group-key) and loads each group's
          ;; siblings once: here all of them share the page as parent.
          sibling-groups (count (distinct (keep #(when (= :block/parent (:a %)) (:v %))
                                                (:tx-data tx-report))))]
      (is (<= block-count
              (count (filter (fn [[k]]
                               (= :frontend.worker.react/block k))
                             affected))))
      (is (= sibling-groups @sibling-lookups)
          (str "siblings looked up once per sibling group, not per inserted block: "
               @sibling-lookups " lookups for " block-count " blocks")))))

(deftest affected-keys-order-list-descendants
  (testing "changing ordered-list parent type affects nested ordered-list descendants"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "Test"}
                  :blocks [{:block/title "Parent"
                            :build/properties {:logseq.property/order-list-type "number"}
                            :build/children [{:block/title "Child"
                                              :build/properties {:logseq.property/order-list-type "number"}
                                              :build/children [{:block/title "Grandchild"
                                                                :build/properties {:logseq.property/order-list-type "number"}}]}]}]}])
          parent (db-test/find-block-by-content @conn "Parent")
          child (db-test/find-block-by-content @conn "Child")
          grandchild (db-test/find-block-by-content @conn "Grandchild")
          tx-report (d/transact! conn
                                 [[:db/retract (:db/id parent) :logseq.property/order-list-type
                                   (:db/id (:logseq.property/order-list-type parent))]])
          affected (worker-react/get-affected-queries-keys tx-report)]
      (is (some #{[:frontend.worker.react/block (:db/id child)]} affected))
      (is (some #{[:frontend.worker.react/block (:db/id grandchild)]} affected)))))

(deftest affected-keys-journals-when-journal-recycled
  (testing "recycling a journal page should refresh journals query key"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:build/journal 20240101}}
                 {:page {:build/journal 20240102}}])
          journal (db-test/find-journal-by-journal-day @conn 20240102)
          tx-report (d/transact! conn [{:db/id (:db/id journal)
                                        :logseq.property/deleted-at 1704196800000}])
          affected (worker-react/get-affected-queries-keys tx-report)]
      (is (some #{[:frontend.worker.react/journals]} affected)))))
