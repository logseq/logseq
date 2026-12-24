(ns logseq.outliner.url-property-children-test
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

(defn- current-value-ids
  [owner property-ident]
  (let [v (get owner property-ident)]
    (cond
      (nil? v) #{}
      (or (sequential? v) (set? v)) (into #{} (map :db/id) v)
      :else #{(:db/id v)})))

(defn- invisible-property-orphans
  "Blocks that still look like property values but are no longer referenced as
   the owner's value, so they are hidden from the outline."
  [owner property-ident]
  (let [current-ids (current-value-ids owner property-ident)]
    (->> (:block/_raw-parent owner)
         (filter :logseq.property/created-from-property)
         (remove #(contains? current-ids (:db/id %)))
         vec)))

(deftest url-property-value-rejects-children-and-single-value-siblings
  (testing "insert as child of a URL property value is rejected"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:url {:logseq.property/type :url}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"
                          :build/properties {:url "https://logseq.com"}}
                   :blocks [{:block/title "sibling"}]}]})
          url-value (db-test/find-block-by-content @conn "https://logseq.com")]
      (is (= :url (:logseq.property/type (:logseq.property/created-from-property url-value))))
      (outliner-core/insert-blocks!
       conn
       [{:block/uuid (random-uuid)
         :block/title "url child"}]
       url-value
       {:sibling? false
        :keep-uuid? true})
      (let [url-value' (d/entity @conn (:db/id url-value))]
        (is (empty? (child-titles url-value')))
        (is (nil? (db-test/find-block-by-content @conn "url child"))))))

  (testing "indent under a URL property value is rejected"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:url-many {:logseq.property/type :url
                                         :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"
                          :build/properties {:url-many #{"https://a.example"
                                                         "https://b.example"}}}}]})
          page (ldb/get-page @conn "page1")
          [url-a url-b] (->> (:user.property/url-many page)
                             ldb/sort-by-order)
          left (ldb/get-left-sibling url-b)
          original-parent-id (:db/id (:block/parent url-b))]
      (is (= 2 (count [url-a url-b])))
      (is (= (:db/id url-a) (:db/id left))
          "The later URL value is a property-value sibling of the earlier one")
      (outliner-core/indent-outdent-blocks! conn [url-b] true)
      (let [url-a' (d/entity @conn (:db/id url-a))
            url-b' (d/entity @conn (:db/id url-b))]
        (is (empty? (child-titles url-a')))
        (is (= original-parent-id (:db/id (:block/parent url-b')))))))

  (testing "move as child of a URL property value is rejected"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:url {:logseq.property/type :url}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"
                          :build/properties {:url "https://logseq.com"}}
                   :blocks [{:block/title "sibling"}]}]})
          url-value (db-test/find-block-by-content @conn "https://logseq.com")
          sibling (db-test/find-block-by-content @conn "sibling")
          original-parent-id (:db/id (:block/parent sibling))]
      (outliner-core/move-blocks! conn [sibling] url-value {:sibling? false})
      (let [url-value' (d/entity @conn (:db/id url-value))
            sibling' (d/entity @conn (:db/id sibling))]
        (is (empty? (child-titles url-value')))
        (is (= original-parent-id (:db/id (:block/parent sibling')))))))

  (testing "move as sibling of a URL property value is rejected"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:url {:logseq.property/type :url}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"
                          :build/properties {:url "https://logseq.com"}}
                   :blocks [{:block/title "page child"}]}]})
          url-value (db-test/find-block-by-content @conn "https://logseq.com")
          page-child (db-test/find-block-by-content @conn "page child")
          original-left (:db/id (ldb/get-left-sibling page-child))
          original-parent-id (:db/id (:block/parent page-child))]
      (outliner-core/move-blocks! conn [page-child] url-value {:sibling? true})
      (let [page-child' (d/entity @conn (:db/id page-child))]
        (is (= original-parent-id (:db/id (:block/parent page-child'))))
        (is (= original-left (:db/id (ldb/get-left-sibling page-child')))))))

  (testing "sibling insert next to a URL property value is rejected"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:url {:logseq.property/type :url}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"
                          :build/properties {:url "https://logseq.com"}}
                   :blocks [{:block/title "page child"}]}]})
          url-value (db-test/find-block-by-content @conn "https://logseq.com")
          page-child (db-test/find-block-by-content @conn "page child")]
      (outliner-core/insert-blocks!
       conn
       [{:block/uuid (random-uuid)
         :block/title "after url"}]
       url-value
       {:sibling? true
        :keep-uuid? true})
      (let [url-value' (d/entity @conn (:db/id url-value))
            page-child' (d/entity @conn (:db/id page-child))]
        (is (nil? (db-test/find-block-by-content @conn "after url")))
        (is (empty? (child-titles url-value')))
        (is (= (:db/id (:block/parent url-value'))
               (:db/id (:block/parent page-child')))
            "Existing page children stay in place")))))

(deftest default-property-value-allows-children
  (testing "insert as child of a default/text property value is allowed"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:default {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"
                          :build/properties {:default "text value"}}}]})
          text-value (db-test/find-block-by-content @conn "text value")]
      (is (= :default (:logseq.property/type (:logseq.property/created-from-property text-value))))
      (outliner-core/insert-blocks!
       conn
       [{:block/uuid (random-uuid)
         :block/title "text child"}]
       text-value
       {:sibling? false
        :keep-uuid? true})
      (let [text-value' (d/entity @conn (:db/id text-value))]
        (is (= ["text child"] (child-titles text-value'))))))

  (testing "indent under a default/text property value is allowed"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:default-many {:logseq.property/type :default
                                             :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"
                          :build/properties {:default-many #{"text a" "text b"}}}}]})
          [text-a text-b] (->> [(db-test/find-block-by-content @conn "text a")
                                (db-test/find-block-by-content @conn "text b")]
                               (remove nil?)
                               ldb/sort-by-order)
          left (ldb/get-left-sibling text-b)]
      (is (= 2 (count [text-a text-b])))
      (is (= (:db/id text-a) (:db/id left))
          "The later text value is a property-value sibling of the earlier one")
      (outliner-core/indent-outdent-blocks! conn [text-b] true)
      (let [text-a' (d/entity @conn (:db/id text-a))
            text-b' (d/entity @conn (:db/id text-b))]
        (is (= [(:block/title text-b)] (child-titles text-a')))
        (is (= (:db/id text-a') (:db/id (:block/parent text-b'))))))))

(deftest moving-block-as-sibling-of-single-value-text-property-does-not-orphan-original
  (testing "drop a child next to a single-value text property value"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:tpro {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page"}
                   :blocks [{:block/title "test block"
                             :build/properties {:tpro "missing block"}}]}]})
          parent (db-test/find-block-by-content @conn "test block")
          value (get parent :user.property/tpro)
          _ (outliner-core/insert-blocks!
             conn
             [{:block/uuid (random-uuid)
               :block/title "new block"}]
             value
             {:sibling? false
              :keep-uuid? true})
          new-block (db-test/find-block-by-content @conn "new block")]
      (is (= "missing block" (:block/title value)))
      (is (= ["new block"] (child-titles (d/entity @conn (:db/id value)))))
      (outliner-core/move-blocks! conn [new-block] value {:sibling? true})
      (let [parent' (d/entity @conn (:db/id parent))
            value' (d/entity @conn (:db/id value))
            new-block' (d/entity @conn (:db/id new-block))
            current-value (get parent' :user.property/tpro)]
        (is (some? (db-test/find-block-by-content @conn "missing block"))
            "The original value still exists")
        (is (= (:db/id value') (:db/id current-value))
            "The original property value is unchanged")
        (is (= "missing block" (:block/title current-value)))
        (is (nil? (:logseq.property/created-from-property new-block'))
            "The dropped block does not become a property value")
        (is (= ["new block"] (child-titles parent'))
            "The dropped block is a visible sibling of the property row")
        (is (= (:db/id parent') (:db/id (:block/parent new-block'))))
        (is (empty? (invisible-property-orphans parent' :user.property/tpro))
            "No invisible property-value orphans remain")))))

(deftest moving-block-as-sibling-of-single-value-text-property-goes-before-existing-children
  (testing "drop below a property row lands before ordinary children, not after them"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:tpro {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page"}
                   :blocks [{:block/title "test block"
                             :build/children [{:block/title "Existing"}]}]}]})
          parent (db-test/find-block-by-content @conn "test block")
          _ (outliner-property/set-block-property! conn (:db/id parent) :user.property/tpro "value")
          value (get (d/entity @conn (:db/id parent)) :user.property/tpro)
          _ (outliner-core/insert-blocks!
             conn
             [{:block/uuid (random-uuid)
               :block/title "New"}]
             value
             {:sibling? false
              :keep-uuid? true})
          new-block (db-test/find-block-by-content @conn "New")]
      (is (some? (:logseq.property/created-from-property value)))
      (is (= ["Existing"] (child-titles (d/entity @conn (:db/id parent)))))
      (outliner-core/move-blocks! conn [new-block] value {:sibling? true})
      (let [parent' (d/entity @conn (:db/id parent))
            new-block' (d/entity @conn (:db/id new-block))]
        (is (nil? (:logseq.property/created-from-property new-block')))
        (is (= ["New" "Existing"] (child-titles parent'))
            "The dropped block is the first ordinary child, above Existing")))))

(deftest repeated-drops-on-single-value-text-property-get-distinct-orders
  (testing "two sibling drops on the same property row do not share an order key"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:tpro {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page"}
                   :blocks [{:block/title "test block"
                             :build/properties {:tpro "value"}
                             :build/children [{:block/title "Existing"}
                                              {:block/title "First"}
                                              {:block/title "Second"}]}]}]})
          parent (db-test/find-block-by-content @conn "test block")
          value (get parent :user.property/tpro)
          first-block (db-test/find-block-by-content @conn "First")
          second-block (db-test/find-block-by-content @conn "Second")]
      (let [existing (db-test/find-block-by-content @conn "Existing")
            before @conn]
        (outliner-core/move-blocks! conn [existing] value {:sibling? true})
        (is (identical? before @conn)
            "Dropping the first child back at the same position is a no-op"))
      (outliner-core/move-blocks! conn [first-block] value {:sibling? true})
      (outliner-core/move-blocks! conn [second-block] value {:sibling? true})
      (let [parent' (d/entity @conn (:db/id parent))
            first' (d/entity @conn (:db/id first-block))
            second' (d/entity @conn (:db/id second-block))]
        (is (not= (:block/order first') (:block/order second'))
            "Separate drops must not reuse the same order key")
        (is (= ["Second" "First" "Existing"] (child-titles parent'))
            "Each drop is inserted at the start of the ordinary children")))))

(deftest moving-block-as-sibling-of-many-text-property-adds-a-value
  (testing "sibling drop next to a many-cardinality text property still adds a value"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:tpro-many {:logseq.property/type :default
                                          :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks
                 [{:page {:block/title "page"}
                   :blocks [{:block/title "test block"
                             :build/properties {:tpro-many #{"alpha"}}
                             :build/children [{:block/title "new block"}]}]}]})
          parent (db-test/find-block-by-content @conn "test block")
          value (some #(when (= "alpha" (:block/title %)) %)
                      (:user.property/tpro-many parent))
          new-block (db-test/find-block-by-content @conn "new block")]
      (outliner-core/move-blocks! conn [new-block] value {:sibling? true})
      (let [parent' (d/entity @conn (:db/id parent))
            new-block' (d/entity @conn (:db/id new-block))
            titles (set (map :block/title (:user.property/tpro-many parent')))]
        (is (= #{"alpha" "new block"} titles))
        (is (= :user.property/tpro-many
               (:db/ident (:logseq.property/created-from-property new-block'))))
        (is (empty? (child-titles parent')))
        (is (empty? (invisible-property-orphans parent' :user.property/tpro-many)))))))

(deftest multiple-url-property-values-allow-sibling-insert-and-move
  (doseq [operation [:insert :move]]
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:url-many {:logseq.property/type :url
                                         :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"
                          :build/properties {:url-many #{"https://a.example"
                                                         "https://b.example"
                                                         "https://c.example"}}}}]})
          page (ldb/get-page @conn "page1")
          [first-value _ last-value] (ldb/sort-by-order (:user.property/url-many page))
          sibling-uuid (if (= :insert operation) (random-uuid) (:block/uuid last-value))]
      (case operation
        :insert (outliner-core/insert-blocks!
                 conn [{:block/uuid sibling-uuid :block/title "https://new.example"}]
                 first-value {:sibling? true :keep-uuid? true})
        :move (outliner-core/move-blocks! conn [last-value] first-value {:sibling? true}))
      (let [sibling (d/entity @conn [:block/uuid sibling-uuid])
            values (:user.property/url-many (d/entity @conn (:db/id page)))]
        (is (= (if (= :insert operation) 4 3) (count values)))
        (is (= (:db/id first-value) (:db/id (ldb/get-left-sibling sibling))))
        (is (= (:db/id page) (:db/id (:block/parent sibling))))
        (is (= :user.property/url-many
               (:db/ident (:logseq.property/created-from-property sibling))))
        (is (every? #(empty? (child-titles %)) values))))))
