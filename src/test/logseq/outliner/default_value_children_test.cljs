(ns logseq.outliner.default-value-children-test
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [logseq.db :as ldb]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.property :as outliner-property]))

(defn- child-titles
  [block]
  (->> (:block/_parent block)
       ldb/sort-by-order
       (mapv :block/title)))

(defn- create-text-property-with-default-value
  [title]
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:p1 {:logseq.property/type :default}}
               :pages-and-blocks
               [{:page {:block/title "page1"}
                 :blocks [{:block/title "sibling"}]}]})
        property (d/entity @conn :user.property/p1)]
    (outliner-property/create-property-text-block!
     conn (:db/id property) :logseq.property/default-value title {})
    (let [property' (d/entity @conn :user.property/p1)
          default-value (:logseq.property/default-value property')]
      {:conn conn
       :property property'
       :default-value default-value
       :sibling (db-test/find-block-by-content @conn "sibling")})))

(deftest default-value-block-rejects-children
  (testing "insert as child of a property default-value is rejected"
    (let [{:keys [conn default-value]} (create-text-property-with-default-value "hello world")]
      (is (= "hello world" (:block/title default-value)))
      (is (= (:db/id default-value)
             (:db/id (:logseq.property/default-value (d/entity @conn :user.property/p1)))))
      (outliner-core/insert-blocks!
       conn
       [{:block/uuid (random-uuid)
         :block/title "nice"}]
       default-value
       {:sibling? false
        :keep-uuid? true})
      (let [default-value' (d/entity @conn (:db/id default-value))]
        (is (empty? (child-titles default-value')))
        (is (nil? (db-test/find-block-by-content @conn "nice"))))))

  (testing "move as child of a property default-value is rejected"
    (let [{:keys [conn default-value sibling]} (create-text-property-with-default-value "hello world")
          original-parent-id (:db/id (:block/parent sibling))]
      (outliner-core/move-blocks! conn [sibling] default-value {:sibling? false})
      (let [default-value' (d/entity @conn (:db/id default-value))
            sibling' (d/entity @conn (:db/id sibling))]
        (is (empty? (child-titles default-value')))
        (is (= original-parent-id (:db/id (:block/parent sibling')))))))

  (testing "regular text property values still allow children"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:p1 {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"
                          :build/properties {:p1 "text value"}}}]})
          text-value (db-test/find-block-by-content @conn "text value")]
      (outliner-core/insert-blocks!
       conn
       [{:block/uuid (random-uuid)
         :block/title "text child"}]
       text-value
       {:sibling? false
        :keep-uuid? true})
      (is (= ["text child"] (child-titles (d/entity @conn (:db/id text-value))))))))

(defn- invisible-property-orphans
  [owner property-ident]
  (let [v (get owner property-ident)
        current-ids (cond
                      (nil? v) #{}
                      (or (sequential? v) (set? v)) (into #{} (map :db/id) v)
                      :else #{(:db/id v)})]
    (->> (:block/_raw-parent owner)
         (filter :logseq.property/created-from-property)
         (remove #(contains? current-ids (:db/id %)))
         vec)))

(deftest deleting-node-value-when-default-exists-does-not-leave-invisible-orphan
  (testing "deleting a node's own text value of a property that has a default"
    (let [{:keys [conn default-value sibling]} (create-text-property-with-default-value "hello")
          _ (outliner-property/set-block-property! conn (:db/id sibling) :user.property/p1 "custom")
          node (d/entity @conn (:db/id sibling))
          value (get node :user.property/p1)
          value-id (:db/id value)]
      (is (some? value-id))
      (is (not= (:db/id default-value) value-id)
          "Editing the node creates a copy instead of sharing the default")
      (outliner-core/delete-blocks! conn [value] {})
      (let [node' (d/entity @conn (:db/id sibling))
            value' (d/entity @conn value-id)
            current (get node' :user.property/p1)]
        (is (or (nil? value')
                (not (:logseq.property/created-from-property value')))
            "The deleted value is gone or converted back into an ordinary block")
        (is (empty? (invisible-property-orphans node' :user.property/p1))
            "No invisible property-value orphans remain")
        (is (or (nil? current)
                (= :logseq.property/empty-placeholder (:db/ident current)))
            "The node does not keep the deleted copy as its value")))))

(deftest deleting-configured-default-value-does-not-leave-invisible-orphan
  (testing "deleting the property's configured default-value block"
    (let [{:keys [conn property default-value]} (create-text-property-with-default-value "hello")
          default-id (:db/id default-value)]
      (outliner-core/delete-blocks! conn [default-value] {})
      (let [property' (d/entity @conn (:db/id property))
            default-value' (d/entity @conn default-id)]
        (is (nil? default-value')
            "The default-value block is actually deleted")
        (is (nil? (:logseq.property/default-value property')))
        (is (empty? (invisible-property-orphans property' :logseq.property/default-value)))))))
