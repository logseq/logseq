(ns logseq.db-sync.worker-test
  (:require [logseq.test-text :refer [sample]]
            [cljs.test :refer [deftest is]]
            [clojure.string :as string]
            [datascript.core :as d]
            [logseq.db :as ldb]
            [logseq.db-sync.order :as sync-order]
            [logseq.db.common.order :as db-order]
            [logseq.db.frontend.schema :as db-schema]
            [logseq.db.test.helper :as db-test]))

(defn- new-conn []
  (d/create-conn db-schema/schema))

(deftest duplicate-order-fix-test
  (let [conn (new-conn)
        parent (random-uuid)
        low (uuid "11111111-1111-4111-8111-111111111111")
        high (uuid "22222222-2222-4222-8222-222222222222")
        child (fn [id order]
                {:block/uuid id :block/parent [:block/uuid parent] :block/order order})
        left (db-order/gen-key nil nil)
        next-key (db-order/gen-key left nil)
        later (db-order/gen-key next-key nil)
        collision (d/transact! conn [{:block/uuid parent}
                                     (child high left)
                                     (child low left)
                                     (child (random-uuid) later)
                                     (child (random-uuid) next-key)])
        siblings #(take 2 (ldb/get-children (d/entity @conn [:block/uuid parent])))]
    (is (= [low high] (mapv :block/uuid (siblings))))
    (sync-order/fix-duplicate-orders! conn (:tx-data collision) {})
    (is (= [low high] (mapv :block/uuid (siblings))))
    (let [[a b] (map :block/order (siblings))]
      (is (neg? (compare a b)))
      (is (neg? (compare b next-key))))))

(deftest separate-property-orders-test
  (let [conn (db-test/create-conn)
        property (d/entid @conn :logseq.property/status)
        value {:block/parent property :block/order "a0"
               :logseq.property/created-from-property property}
        report (d/transact! conn [(assoc value :block/uuid (random-uuid))
                                  (assoc value :block/uuid (random-uuid)
                                         :block/closed-value-property [property])])]
    (is (some? property))
    (is (nil? (sync-order/fix-duplicate-orders! conn (:tx-data report) {})))))

(deftest delete-rewrites-the-current-title-test
  (doseq [[edit expected] [[nil (str "See " (sample "Beta"))]
                           [(sample "New text") (sample "New text")]
                           ["See %s after merge" (str "See " (sample "Beta") " after merge")]]]
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks [{:page {:block/title (sample "Page")}
                                     :blocks [{:block/title (sample "Alpha")} {:block/title (sample "Beta")}]}]})
          target (db-test/find-block-by-content @conn (sample "Beta"))
          id (:db/id (db-test/find-block-by-content @conn (sample "Alpha")))
          link (str "[[" (:block/uuid target) "]]")]
      (d/transact! conn [[:db/add id :block/title (str "See " link)]
                         [:db/add id :block/refs (:db/id target)]])
      (ldb/transact! conn (cond-> [[:db/retractEntity (:db/id target)]]
                            edit (conj [:db/add id :block/title (string/replace edit "%s" link)])))
      (is (= expected (:block/title (d/entity @conn id))))
      (is (empty? (:block/refs (d/entity @conn id)))))))
