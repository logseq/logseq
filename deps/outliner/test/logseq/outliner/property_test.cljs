(ns logseq.outliner.property-test
  (:require [cljs.test :refer [deftest is testing are]]
            [datascript.core :as d]
            [logseq.db :as ldb]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.page :as outliner-page]
            [logseq.outliner.property :as outliner-property]))

(deftest upsert-property!
  (testing "Creates a property"
    (let [conn (db-test/create-conn-with-blocks [])
          _ (outliner-property/upsert-property! conn nil {:logseq.property/type :number} {:property-name "num"})]
      (is (= :number
             (:logseq.property/type (d/entity @conn :user.property/num)))
          "Creates property with property-name")))

  (testing "Updates a property"
    (let [conn (db-test/create-conn-with-blocks {:properties {:num {:logseq.property/type :number}}})
          old-updated-at (:block/updated-at (d/entity @conn :user.property/num))]

      (testing "and change its cardinality"
        (outliner-property/upsert-property! conn :user.property/num {:db/cardinality :many} {})
        (is (db-property/many? (d/entity @conn :user.property/num)))
        (is (> (:block/updated-at (d/entity @conn :user.property/num))
               old-updated-at)))

      (testing "and change its type from a ref to a non-ref type"
        (outliner-property/upsert-property! conn :user.property/num {:logseq.property/type :checkbox} {})
        (is (= :checkbox (:logseq.property/type (d/entity @conn :user.property/num))))
        (is (= nil (:db/valueType (d/entity @conn :user.property/num))))
        (is (not (db-property/many? (d/entity @conn :user.property/num)))))))

  (testing "Multiple properties that generate the same initial :db/ident"
    (let [conn (db-test/create-conn-with-blocks [])]
      (outliner-property/upsert-property! conn nil {:logseq.property/type :default} {:property-name "p1"})
      (outliner-property/upsert-property! conn nil {} {:property-name "p1"})
      (outliner-property/upsert-property! conn nil {} {:property-name "p1"})

      (is (= {:block/name "p1" :block/title "p1" :logseq.property/type :default}
             (select-keys (d/entity @conn :user.property/p1) [:block/name :block/title :logseq.property/type]))
          "Existing db/ident does not get modified")
      (is (= "p1"
             (:block/title (d/entity @conn :user.property/p1-1)))
          "2nd property gets unique ident")
      (is (= "p1"
             (:block/title (d/entity @conn :user.property/p1-2)))
          "3rd property gets unique ident"))))

(deftest upsert-property-rejects-type-change-with-existing-data
  (testing "Changing type is rejected when property has values"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:status "active"}}]}])]
      (is (thrown-with-msg?
           js/Error #"Disallowed type change with existing data"
           (outliner-property/upsert-property! conn :user.property/status {:logseq.property/type :number} {})))))

  (testing "Changing type is allowed when property has no values"
    (let [conn (db-test/create-conn-with-blocks {:properties {:empty-prop {:logseq.property/type :default}}})]
      (outliner-property/upsert-property! conn :user.property/empty-prop {:logseq.property/type :number} {})
      (is (= :number (:logseq.property/type (d/entity @conn :user.property/empty-prop)))))))

(deftest upsert-property-converts-plain-page
  (let [conn (db-test/create-conn)
        [_ page-uuid] (outliner-page/create! conn "PlainPage" {})
        page (d/entity @conn [:block/uuid page-uuid])
        property (outliner-property/upsert-property!
                  conn nil {:logseq.property/type :default}
                  {:property-name "PlainPage"
                   :properties {:db/id (:db/id page)}})
        converted (d/entity @conn (:db/id page))]
    (is (ldb/property? property))
    (is (= (:db/id page) (:db/id converted)))
    (is (ldb/property? converted))
    (is (not (ldb/internal-page? converted)))))

(deftest upsert-property-refuses-namespaced-page
  (let [conn (db-test/create-conn)
        [_ bar-uuid] (outliner-page/create! conn "Foo/Bar" {:split-namespace? true})
        bar (d/entity @conn [:block/uuid bar-uuid])
        foo (ldb/get-page @conn "foo")
        convert-error (fn [page property-name]
                        (try
                          (outliner-property/upsert-property!
                           conn nil {:logseq.property/type :default}
                           {:property-name property-name
                            :properties {:db/id (:db/id page)}})
                          nil
                          (catch :default e e)))]
    (testing "Namespace child"
      (let [err (convert-error bar "Bar")
            bar' (d/entity @conn (:db/id bar))]
        (is (= :notification (:type (ex-data err))))
        (is (= :page.convert/page-to-property-namespaced
               (get-in (ex-data err) [:payload :i18n-key])))
        (is (ldb/internal-page? bar'))
        (is (not (ldb/property? bar')))))

    (testing "Namespace root"
      (let [err (convert-error foo "Foo")
            foo' (d/entity @conn (:db/id foo))]
        (is (= :notification (:type (ex-data err))))
        (is (= :page.convert/page-to-property-namespaced
               (get-in (ex-data err) [:payload :i18n-key])))
        (is (ldb/internal-page? foo'))
        (is (not (ldb/property? foo')))))))

(deftest upsert-property-type-change-to-non-cardinality-type-resets-many
  (testing "changing an unused many property to checkbox or datetime restores :one"
    (doseq [property-type [:checkbox :datetime]]
      (let [conn (db-test/create-conn-with-blocks
                  {:properties {:note {:logseq.property/type :default}}})]
        (outliner-property/upsert-property! conn :user.property/note {:db/cardinality :many} {})
        (outliner-property/upsert-property! conn :user.property/note {:logseq.property/type property-type} {})
        (is (= property-type (:logseq.property/type (d/entity @conn :user.property/note))))
        (is (not (db-property/many? (d/entity @conn :user.property/note)))))))
  (testing "changing an unused many property to another cardinality type keeps :many"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:note {:logseq.property/type :default}}})]
      (outliner-property/upsert-property! conn :user.property/note {:db/cardinality :many} {})
      (outliner-property/upsert-property! conn :user.property/note {:logseq.property/type :number} {})
      (is (= :number (:logseq.property/type (d/entity @conn :user.property/note))))
      (is (db-property/many? (d/entity @conn :user.property/note))))))

(deftest upsert-property-schema-restore-skips-many-to-one-when-other-fields-present
  (testing "replaying a schema that includes :one plus type keeps :many when values exist"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:note "text 1"}}]}])]
      (outliner-property/upsert-property! conn :user.property/note {:db/cardinality :many} {})
      (outliner-property/upsert-property! conn :user.property/note
                                          {:logseq.property/type :default
                                           :db/cardinality :one}
                                          {})
      (is (db-property/many? (d/entity @conn :user.property/note)))
      (is (set? (:user.property/note (db-test/find-block-by-content @conn "b1")))))))

(deftest upsert-property-omitted-cardinality-keeps-many-with-closed-values
  (testing "omitting :db/cardinality does not convert many to one when choices exist"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:status {:logseq.property/type :default
                                       :build/closed-values [{:value "active"}]}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "b1" :build/properties {:status "active"}}]}]})]
      (outliner-property/upsert-property! conn :user.property/status {:db/cardinality :many} {})
      (is (db-property/many? (d/entity @conn :user.property/status)))
      (outliner-property/upsert-property! conn :user.property/status {:logseq.property/type :default} {})
      (is (db-property/many? (d/entity @conn :user.property/status)))
      (is (set? (:user.property/status (db-test/find-block-by-content @conn "b1")))))))

(deftest upsert-property-rejects-many-to-one-with-existing-data
  (testing "Changing many to one is rejected when property has values"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:note "text 1"}}]}])]
      (outliner-property/upsert-property! conn :user.property/note {:db/cardinality :many} {})
      (is (db-property/many? (d/entity @conn :user.property/note)))
      (is (thrown-with-msg?
           js/Error #"Disallowed many to one conversion"
           (outliner-property/upsert-property! conn :user.property/note {:db/cardinality :one} {}))))))

(deftest convert-property-input-string
  (testing "Convert property input string according to its schema type"
    (let [test-uuid (random-uuid)]
      (are [x y]
           (= (let [[schema-type value] x]
                (outliner-property/convert-property-input-string nil {:logseq.property/type schema-type} value)) y)
        [:number "1"] 1
        [:number "1.2"] 1.2
        [:url test-uuid] test-uuid
        [:date test-uuid] test-uuid
        [:any test-uuid] test-uuid
        [nil test-uuid] test-uuid))))

(deftest create-property-text-block!
  (testing "Create a new :default property value"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:default "foo"}}
                           {:block/title "b2"}]}])
          block (db-test/find-block-by-content @conn "b2")
          ;; Use same args as outliner.op
          _ (outliner-property/create-property-text-block! conn (:db/id block) :user.property/default "" {})
          new-property-value (:user.property/default (db-test/find-block-by-content @conn "b2"))]

      (is (some? (:db/id new-property-value)) "New property value created")
      (is (= "" (db-property/property-value-content new-property-value))
          "Property value has correct content")
      (is (= :user.property/default
             (get-in (d/entity @conn (:db/id new-property-value)) [:logseq.property/created-from-property :db/ident]))
          "Has correct created-from-property")))

  (testing "Create cases for a new :one :number property value"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:num 2}}
                           {:block/title "b2"}]}])
          block (db-test/find-block-by-content @conn "b2")
          ;; Use same args as outliner.op
          _ (outliner-property/create-property-text-block! conn (:db/id block) :user.property/num "3" {})
          new-property-value (:user.property/num (db-test/find-block-by-content @conn "b2"))]

      (is (some? (:db/id new-property-value)) "New property value created")
      (is (= 3 (db-property/property-value-content new-property-value))
          "Property value has correct content")
      (is (= :user.property/num
             (get-in (d/entity @conn (:db/id new-property-value)) [:logseq.property/created-from-property :db/ident]))
          "Has correct created-from-property")

      (is (thrown-with-msg?
           js/Error
           #"Can't convert"
           (outliner-property/create-property-text-block! conn (:db/id block) :user.property/num "Not a number" {}))
          "Wrong value isn't transacted")))

  (testing "Create new :many :number property values"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:num-many #{2}}}
                           {:block/title "b2"}]}])
          block (db-test/find-block-by-content @conn "b2")
          ;; Use same args as outliner.op
          _ (outliner-property/create-property-text-block! conn (:db/id block) :user.property/num-many "3" {})
          _ (outliner-property/create-property-text-block! conn (:db/id block) :user.property/num-many "4" {})
          _ (outliner-property/create-property-text-block! conn (:db/id block) :user.property/num-many "5" {})
          new-property-values (:user.property/num-many (db-test/find-block-by-content @conn "b2"))]

      (is (seq new-property-values) "New property values created")
      (is (= #{3 4 5} (set (map db-property/property-value-content new-property-values)))
          "Property value has correct content")))

  (testing "Create a default value for a :number property"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:num {:logseq.property/type :number}}})
          property-id (:db/id (d/entity @conn :user.property/num))
          ;; Use same args as outliner.op
          _ (outliner-property/create-property-text-block! conn property-id :logseq.property/default-value "5" {})
          default-value (:logseq.property/default-value (d/entity @conn property-id))]
      (is (= 5 (db-property/property-value-content default-value))
          "Default value is stored as a number"))))

(deftest set-block-property-basic-cases
  (testing "Set a :number value with existing value"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:num 2}}
                           {:block/title "b2"}]}])
          property-value (:user.property/num (db-test/find-block-by-content @conn "b1"))
          _ (assert (:db/id property-value))
          block-uuid (:block/uuid (db-test/find-block-by-content @conn "b2"))
          _ (outliner-property/set-block-property! conn [:block/uuid block-uuid] :user.property/num (:db/id property-value))]
      (is (= (:db/id property-value)
             (:db/id (:user.property/num (db-test/find-block-by-content @conn "b2")))))
      (let [empty-placeholder-id (:db/id (d/entity @conn :logseq.property/empty-placeholder))]
        (outliner-property/set-block-property! conn [:block/uuid block-uuid] :user.property/num empty-placeholder-id)
        (is (= empty-placeholder-id
               (:logseq.property/value (:user.property/num (d/entity @conn [:block/uuid block-uuid]))))))))

  (testing "Update a :number value with existing value"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:num 2}}
                           {:block/title "b2" :build/properties {:num 3}}]}])
          property-value (:user.property/num (db-test/find-block-by-content @conn "b1"))
          _ (assert (:db/id property-value))
          block-uuid (:block/uuid (db-test/find-block-by-content @conn "b2"))
          _ (outliner-property/set-block-property! conn [:block/uuid block-uuid] :user.property/num (:db/id property-value))]
      (is (= (:db/id property-value)
             (:db/id (:user.property/num (db-test/find-block-by-content @conn "b2"))))))))

(deftest set-block-property-skips-identical-many-ref-values
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:nodes {:logseq.property/type :node :db/cardinality :db.cardinality/many}}
               :pages-and-blocks [{:page {:block/title "page1"}
                                   :blocks [{:block/title "b1"
                                             :build/properties {:nodes #{[:build/page {:block/title "A"}]
                                                                         [:build/page {:block/title "B"}]}}}]}]})
        block-id (:db/id (db-test/find-block-by-content @conn "b1"))
        value-ids (set (map :db/id (:user.property/nodes (d/entity @conn block-id))))
        tx-count (atom 0)]
    (is (= 2 (count value-ids)))
    (d/listen! conn ::count-txs (fn [_] (swap! tx-count inc)))
    (outliner-property/set-block-property! conn block-id :user.property/nodes (vec value-ids))
    (outliner-property/set-block-property! conn block-id :user.property/nodes value-ids)
    (d/unlisten! conn ::count-txs)
    (is (zero? @tx-count) "Setting the values a block already has transacts nothing")))

(deftest batch-set-property-stores-explicit-literal-numbers
  (testing "Literal integers including 0, negatives, and coincidental entity ids store as numbers"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1"}
                           {:block/title "b2"}]}])
          _ (outliner-property/upsert-property! conn nil {:logseq.property/type :number} {:property-name "rating"})
          b1-uuid (:block/uuid (db-test/find-block-by-content @conn "b1"))
          b2-uuid (:block/uuid (db-test/find-block-by-content @conn "b2"))]
      (outliner-property/batch-set-property! conn [b1-uuid] :user.property/rating 0 {:entity-id? false})
      (is (= 0 (db-property/property-value-content
                (:user.property/rating (db-test/find-block-by-content @conn "b1")))))

      (outliner-property/batch-set-property! conn [b1-uuid] :user.property/rating -3 {:entity-id? false})
      (is (= -3 (db-property/property-value-content
                 (:user.property/rating (db-test/find-block-by-content @conn "b1")))))

      (outliner-property/batch-set-property! conn [b1-uuid] :user.property/rating 2 {:entity-id? false})
      (let [value-block-id (:db/id (:user.property/rating (db-test/find-block-by-content @conn "b1")))]
        (outliner-property/batch-set-property! conn [b2-uuid] :user.property/rating value-block-id {:entity-id? false})
        (is (= value-block-id
               (db-property/property-value-content
                (:user.property/rating (db-test/find-block-by-content @conn "b2"))))
            "A number that coincides with another value block's entity id is stored as that number")
        (is (not= value-block-id
                  (:db/id (:user.property/rating (db-test/find-block-by-content @conn "b2"))))
            "Does not reuse the other block's value entity")
        (is (not= 2
                  (db-property/property-value-content
                   (:user.property/rating (db-test/find-block-by-content @conn "b2")))))
        (outliner-property/batch-set-property! conn [b2-uuid] :user.property/rating value-block-id {:entity-id? true})
        (is (= value-block-id (:db/id (:user.property/rating (db-test/find-block-by-content @conn "b2")))))
        (is (= 2 (db-property/property-value-content
                  (:user.property/rating (db-test/find-block-by-content @conn "b2")))))))))

(deftest number-closed-choices-preserve-implicit-entity-ids
  (let [first-choice (random-uuid)
        second-choice (random-uuid)
        conn (db-test/create-conn-with-blocks
              {:properties {:rating {:logseq.property/type :number
                                     :build/closed-values [{:uuid first-choice :value 1}
                                                           {:uuid second-choice :value 2}]}}
               :pages-and-blocks [{:page {:block/title "page1"}
                                   :blocks [{:block/title "b1"}]}]})
        block-id (:db/id (db-test/find-block-by-content @conn "b1"))
        first-id (:db/id (d/entity @conn [:block/uuid first-choice]))
        second-id (:db/id (d/entity @conn [:block/uuid second-choice]))]
    (outliner-property/batch-set-property! conn [block-id] :user.property/rating first-id)
    (is (= first-id (:db/id (:user.property/rating (d/entity @conn block-id)))))
    (outliner-property/set-block-property! conn block-id :user.property/rating second-id)
    (is (= second-id (:db/id (:user.property/rating (d/entity @conn block-id)))))
    (is (= 2 (db-property/property-value-content (:user.property/rating (d/entity @conn block-id)))))))

(deftest batch-set-many-numbers-preserves-literal-mode
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "b1" :build/properties {:ratings #{2}}}
                         {:block/title "b2"}]}])
        value-id (:db/id (first (:user.property/ratings (db-test/find-block-by-content @conn "b1"))))
        block-id (:db/id (db-test/find-block-by-content @conn "b2"))]
    (outliner-property/batch-set-property! conn [block-id] :user.property/ratings [0 -3 value-id] {:entity-id? false})
    (is (= #{0 -3 value-id}
           (set (map db-property/property-value-content (:user.property/ratings (d/entity @conn block-id))))))))

(deftest set-block-property-with-non-ref-values
  (testing "Setting :default with same property value reuses existing entity"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:logseq.property/order-list-type "number"}}
                           {:block/title "b2"}]}])
          property-value (:logseq.property/order-list-type (db-test/find-block-by-content @conn "b1"))
          block-uuid (:block/uuid (db-test/find-block-by-content @conn "b2"))
          ;; Use same args as outliner.op
          _ (outliner-property/set-block-property! conn [:block/uuid block-uuid] :logseq.property/order-list-type "number")]
      (is (some? (:db/id (:logseq.property/order-list-type (db-test/find-block-by-content @conn "b2"))))
          "New block has property set")
      (is (= (:db/id property-value)
             (:db/id (:logseq.property/order-list-type (db-test/find-block-by-content @conn "b2")))))))

  (testing "Setting :checkbox with same property value reuses existing entity"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:checkbox true}}
                           {:block/title "b2"}]}])
          property-value (:user.property/checkbox (db-test/find-block-by-content @conn "b1"))
          block-uuid (:block/uuid (db-test/find-block-by-content @conn "b2"))
          ;; Use same args as outliner.op
          _ (outliner-property/set-block-property! conn [:block/uuid block-uuid] :user.property/checkbox true)]
      (is (true? (:user.property/checkbox (db-test/find-block-by-content @conn "b2")))
          "New block has property set")
      (is (= property-value (:user.property/checkbox (db-test/find-block-by-content @conn "b2")))))))

(defn- stored-property-id
  "Read a property from datoms only. Entity lookup can return a default."
  [db eid property-id]
  (when-let [v (get (d/pull db [property-id] eid) property-id)]
    (if (map? v) (:db/id v) v)))

(deftest remove-block-property!
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "b1" :build/properties {:default "foo"}}]}])
        block (db-test/find-block-by-content @conn "b1")
        _ (assert (:user.property/default block))
        ;; Use same args as outliner.op
        _ (outliner-property/remove-block-property! conn [:block/uuid (:block/uuid block)] :user.property/default)
        updated-block (db-test/find-block-by-content @conn "b1")]
    (is (some? updated-block))
    (is (nil? (:user.property/default updated-block)) "Block property is deleted")))

(deftest remove-block-property-with-default-value
  (testing "Removing a node-owned text property with a default value clears then retracts it"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:p1 {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "b1"}]}]})
          property (d/entity @conn :user.property/p1)
          _ (outliner-property/create-property-text-block!
             conn (:db/id property) :logseq.property/default-value "hello" {})
          default-value (:logseq.property/default-value (d/entity @conn :user.property/p1))
          block (db-test/find-block-by-content @conn "b1")
          empty-placeholder-id (:db/id (d/entity @conn :logseq.property/empty-placeholder))]
      (outliner-property/set-block-property!
       conn (:db/id block) :user.property/p1 (:db/id default-value))
      (is (= (:db/id default-value)
             (stored-property-id @conn (:db/id block) :user.property/p1)))

      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (= empty-placeholder-id
             (stored-property-id @conn (:db/id block) :user.property/p1))
          "The first remove clears to empty-placeholder so the default is not re-applied")
      (is (some? (d/entity @conn (:db/id default-value)))
          "The default-value entity is not deleted")
      (is (= (:db/id default-value)
             (:db/id (:logseq.property/default-value (d/entity @conn :user.property/p1))))
          "The property still points at its configured default")
      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (nil? (stored-property-id @conn (:db/id block) :user.property/p1))
          "Delete-from-node after the cleared value retracts the property")))

  (testing "A second remove after empty-placeholder retracts the property"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:p1 {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "b1"}]}]})
          property (d/entity @conn :user.property/p1)
          _ (outliner-property/create-property-text-block!
             conn (:db/id property) :logseq.property/default-value "hello" {})
          block (db-test/find-block-by-content @conn "b1")
          empty-placeholder-id (:db/id (d/entity @conn :logseq.property/empty-placeholder))]
      (d/transact! conn [{:db/id (:db/id block)
                          :user.property/p1 :logseq.property/empty-placeholder}])
      (is (= empty-placeholder-id
             (stored-property-id @conn (:db/id block) :user.property/p1)))

      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (nil? (stored-property-id @conn (:db/id block) :user.property/p1))
          "Backspace on an empty defaulted property retracts it from the node")
      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (nil? (stored-property-id @conn (:db/id block) :user.property/p1))
          "A further remove is a no-op once the property is gone")))

  (testing "Clearing a copied default value, then removing, retracts the property"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:p1 {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "b1"}]}]})
          property (d/entity @conn :user.property/p1)
          _ (outliner-property/create-property-text-block!
             conn (:db/id property) :logseq.property/default-value "hello" {})
          default-value (:logseq.property/default-value (d/entity @conn :user.property/p1))
          block (db-test/find-block-by-content @conn "b1")
          empty-placeholder-id (:db/id (d/entity @conn :logseq.property/empty-placeholder))]
      (outliner-property/set-block-property! conn (:db/id block) :user.property/p1 "hello")
      (let [copied-value (:user.property/p1 (d/entity @conn (:db/id block)))]
        (is (some? copied-value))
        (is (not= (:db/id default-value) (:db/id copied-value))
            "Applying the property creates a node-owned copy of the default")
        (outliner-core/delete-blocks! conn [copied-value] {})
        (is (= empty-placeholder-id
               (stored-property-id @conn (:db/id block) :user.property/p1))
            "Backspace on the copied value clears to empty-placeholder so the default is not re-applied while editing"))
      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (nil? (stored-property-id @conn (:db/id block) :user.property/p1))
          "Delete-from-node after the cleared value retracts the property")))

  (testing "Class-provided defaults stay cleared as empty-placeholder"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:p1 {:logseq.property/type :default}}
                 :classes {:C1 {:build/class-properties [:p1]}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "b1" :build/tags [:C1]}]}]})
          property (d/entity @conn :user.property/p1)
          _ (outliner-property/create-property-text-block!
             conn (:db/id property) :logseq.property/default-value "hello" {})
          default-value (:logseq.property/default-value (d/entity @conn :user.property/p1))
          block (db-test/find-block-by-content @conn "b1")
          empty-placeholder-id (:db/id (d/entity @conn :logseq.property/empty-placeholder))]
      (outliner-property/set-block-property!
       conn (:db/id block) :user.property/p1 (:db/id default-value))
      (is (= (:db/id default-value)
             (stored-property-id @conn (:db/id block) :user.property/p1)))
      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (= empty-placeholder-id
             (stored-property-id @conn (:db/id block) :user.property/p1))
          "Clearing a class-provided default writes empty-placeholder so the default is not re-applied")
      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (= empty-placeholder-id
             (stored-property-id @conn (:db/id block) :user.property/p1))
          "A further remove keeps empty-placeholder; retracting would show the class default again")))

  (testing "Class-provided properties without a default are still retracted"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:p1 {:logseq.property/type :default}}
                 :classes {:C1 {:build/class-properties [:p1]}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "b1"
                             :build/tags [:C1]
                             :build/properties {:p1 "foo"}}]}]})
          block (db-test/find-block-by-content @conn "b1")]
      (is (some? (stored-property-id @conn (:db/id block) :user.property/p1)))
      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (nil? (stored-property-id @conn (:db/id block) :user.property/p1))
          "A class-provided property without a default is not converted to empty-placeholder")))

  (testing "Removing an absent node-owned property does not delete the graph default"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:p1 {:logseq.property/type :default}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "b1"}]}]})
          property (d/entity @conn :user.property/p1)
          _ (outliner-property/create-property-text-block!
             conn (:db/id property) :logseq.property/default-value "hello" {})
          default-value (:logseq.property/default-value (d/entity @conn :user.property/p1))
          block (db-test/find-block-by-content @conn "b1")]
      (is (nil? (stored-property-id @conn (:db/id block) :user.property/p1))
          "The node does not store the property")
      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (nil? (stored-property-id @conn (:db/id block) :user.property/p1))
          "A remove with no stored value does not add empty-placeholder")
      (is (some? (d/entity @conn (:db/id default-value)))
          "The default-value entity is not deleted")
      (is (= (:db/id default-value)
             (:db/id (:logseq.property/default-value (d/entity @conn :user.property/p1))))
          "The property still points at its configured default")))

  (testing "Clearing a non-default number value keeps empty-placeholder, then a second remove retracts"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:p1 {:logseq.property/type :number}}
                 :pages-and-blocks
                 [{:page {:block/title "page1"}
                   :blocks [{:block/title "b1"}]}]})
          property (d/entity @conn :user.property/p1)
          _ (outliner-property/create-property-text-block!
             conn (:db/id property) :logseq.property/default-value "5" {})
          default-value (:logseq.property/default-value (d/entity @conn :user.property/p1))
          block (db-test/find-block-by-content @conn "b1")
          empty-placeholder-id (:db/id (d/entity @conn :logseq.property/empty-placeholder))]
      (outliner-property/set-block-property! conn (:db/id block) :user.property/p1 8)
      (is (not= (:db/id default-value)
                (stored-property-id @conn (:db/id block) :user.property/p1)))
      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (= empty-placeholder-id
             (stored-property-id @conn (:db/id block) :user.property/p1))
          "The first remove clears to empty-placeholder so the default is not re-applied")
      (is (some? (d/entity @conn (:db/id default-value)))
          "The default-value entity is not deleted")
      (outliner-property/remove-block-property! conn (:db/id block) :user.property/p1)
      (is (nil? (stored-property-id @conn (:db/id block) :user.property/p1))
          "Delete-from-node after the cleared value retracts the property"))))

(deftest remove-block-property-status-from-todo-task
  (testing "Removing Todo from a Task with no other task properties also removes #Task"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "task"
                            :build/tags [:logseq.class/Task]
                            :build/properties {:logseq.property/status :logseq.property/status.todo}}]}])
          block (db-test/find-block-by-content @conn "task")]
      (outliner-property/remove-block-property! conn (:db/id block) :logseq.property/status)
      (is (nil? (stored-property-id @conn (:db/id block) :logseq.property/status))
          "Status is retracted instead of being saved as empty-placeholder")
      (is (not (contains? (set (map :db/ident (:block/tags (d/entity @conn (:db/id block)))))
                          :logseq.class/Task))
          "The Task tag is removed when status is the only task property")))

  (testing "Removing implicit Todo from a Task with no other task properties also removes #Task"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "implicit task"
                            :build/tags [:logseq.class/Task]}]}])
          block (db-test/find-block-by-content @conn "implicit task")]
      (is (nil? (stored-property-id @conn (:db/id block) :logseq.property/status)))
      (outliner-property/remove-block-property! conn (:db/id block) :logseq.property/status)
      (is (nil? (stored-property-id @conn (:db/id block) :logseq.property/status)))
      (is (not (contains? (set (map :db/ident (:block/tags (d/entity @conn (:db/id block)))))
                          :logseq.class/Task))
          "The Task tag is removed when the implicit default is cleared"))))

(deftest remove-block-property-datetime
  (testing "Removing a datetime property does not treat the timestamp as an entity id"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "task"
                            :build/tags [:logseq.class/Task]}]}])
          block (db-test/find-block-by-content @conn "task")
          deadline-ms 1770710400000]
      (outliner-property/set-block-property!
       conn (:db/id block) :logseq.property/deadline deadline-ms)
      (is (= deadline-ms
             (stored-property-id @conn (:db/id block) :logseq.property/deadline)))
      (outliner-property/remove-block-property! conn (:db/id block) :logseq.property/deadline)
      (is (nil? (stored-property-id @conn (:db/id block) :logseq.property/deadline))
          "Deadline is retracted without resolving the timestamp as an entity"))))

(deftest batch-set-property!
  (testing "Set built-in property values for multiple blocks"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "item 1"}
                           {:block/title "item 2"}]}])
          block-ids (map #(-> (db-test/find-block-by-content @conn %) :block/uuid) ["item 1" "item 2"])
          _ (outliner-property/batch-set-property! conn block-ids :logseq.property/order-list-type "number")
          updated-blocks (map #(db-test/find-block-by-content @conn %) ["item 1" "item 2"])]
      (is (= ["number" "number"]
             (map #(db-property/property-value-content (:logseq.property/order-list-type %))
                  updated-blocks))
          "Property values are batch set")))

  (testing "Set custom default-many property values from string vector"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:user.property/reproducible-steps {:logseq.property/type :default
                                                                 :db/cardinality :db.cardinality/many
                                                                 :logseq.property/public? true}}
                 :pages-and-blocks [{:page {:block/title "page1"}
                                     :blocks [{:block/title "target"}]}]})
          block-id (:block/uuid (db-test/find-block-by-content @conn "target"))]
      (outliner-property/batch-set-property! conn [block-id] :user.property/reproducible-steps ["Step 1" "Step 2" "Step 3"])
      (is (= #{"Step 1" "Step 2" "Step 3"}
             (->> (:user.property/reproducible-steps (d/entity @conn [:block/uuid block-id]))
                  (map db-property/property-value-content)
                  set))
          "String vector values are persisted as many property values")))

  (testing "Set custom default-many property values from id vector"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:user.property/reproducible-steps {:logseq.property/type :default
                                                                 :db/cardinality :db.cardinality/many
                                                                 :logseq.property/public? true}}
                 :pages-and-blocks [{:page {:block/title "page1"}
                                     :blocks [{:block/title "source"
                                               :build/properties {:user.property/reproducible-steps #{"Step 1" "Step 2" "Step 3"}}}
                                              {:block/title "target"}]}]})
          source-values (->> (:user.property/reproducible-steps (db-test/find-block-by-content @conn "source"))
                             (map :db/id)
                             vec)
          target-id (:block/uuid (db-test/find-block-by-content @conn "target"))]
      (outliner-property/batch-set-property! conn [target-id] :user.property/reproducible-steps source-values)
      (is (= #{"Step 1" "Step 2" "Step 3"}
             (->> (:user.property/reproducible-steps (d/entity @conn [:block/uuid target-id]))
                  (map db-property/property-value-content)
                  set))
          "Id vector values are persisted as many property values")))

  (testing "Invalid many values throw and don't partially persist"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:user.property/reproducible-steps {:logseq.property/type :default
                                                                 :db/cardinality :db.cardinality/many
                                                                 :logseq.property/public? true}}
                 :pages-and-blocks [{:page {:block/title "page1"}
                                     :blocks [{:block/title "target"}]}]})
          block-id (:block/uuid (db-test/find-block-by-content @conn "target"))]
      (is (thrown-with-msg?
           js/Error
           #"Schema validation failed"
           (outliner-property/batch-set-property! conn [block-id] :user.property/reproducible-steps [999999])))
      (is (nil? (:user.property/reproducible-steps (d/entity @conn [:block/uuid block-id])))
          "No partial values are persisted on failure"))))

(deftest status-property-setting-classes
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:Cat {}
                         :Project {:build/class-properties [:logseq.property/status]}}
               :pages-and-blocks
               [{:page {:block/title "page1"}
                 :blocks [{:block/title ""}
                          {:block/title "cat task" :build/tags [:Cat]}
                          {:block/title "project task" :build/tags [:Project]}]}]})
        page1 (:block/uuid (db-test/find-page-by-title @conn "page1"))
        [empty-task cat-task project]
        (map #(:block/uuid (db-test/find-block-by-content @conn %)) ["" "cat task" "project task"])]

    (outliner-property/batch-set-property! conn [empty-task] :logseq.property/status :logseq.property/status.doing)
    (is (= [:logseq.class/Task]
           (mapv :db/ident (:block/tags (d/entity @conn [:block/uuid empty-task]))))
        "Adds Task to block when it is not tagged")

    (outliner-property/batch-set-property! conn [page1] :logseq.property/status :logseq.property/status.doing)
    (is (= #{:logseq.class/Task :logseq.class/Page}
           (set (map :db/ident (:block/tags (d/entity @conn [:block/uuid page1])))))
        "Adds Task to page without tag")

    (outliner-property/batch-set-property! conn [cat-task] :logseq.property/status :logseq.property/status.doing)
    (is (= #{:logseq.class/Task :user.class/Cat}
           (set (map :db/ident (:block/tags (d/entity @conn [:block/uuid cat-task])))))
        "Adds Task to tagged block when its classes do not provide status")

    (outliner-property/batch-set-property! conn [project] :logseq.property/status :logseq.property/status.doing)
    (is (= [:user.class/Project]
           (mapv :db/ident (:block/tags (d/entity @conn [:block/uuid project]))))
        "Doesn't add Task to block when its class provides status")))

(deftest task-child-class-does-not-add-parent-task-tag
  (let [tag-idents (fn [conn block-uuid]
                     (set (map :db/ident (:block/tags (d/entity @conn [:block/uuid block-uuid])))))]
    (doseq [[property-id value]
            [[:logseq.property/status :logseq.property/status.doing]
             [:logseq.property/scheduled 1783612800000]
             [:logseq.property/deadline 1783699200000]]]
      (testing (str property-id)
        (let [conn (db-test/create-conn-with-blocks
                    {:classes {:Work {:build/class-extends [:logseq.class/Task]}}
                     :pages-and-blocks
                     [{:page {:block/title "plain page"}}
                      {:page {:block/title "work page" :build/tags [:Work]}
                       :blocks [{:block/title "work block" :build/tags [:Work]}]}]})
              plain-page (:block/uuid (db-test/find-page-by-title @conn "plain page"))
              work-page (:block/uuid (db-test/find-page-by-title @conn "work page"))
              work-block (:block/uuid (db-test/find-block-by-content @conn "work block"))]
          (outliner-property/batch-set-property! conn [plain-page] property-id value)
          (is (= #{:logseq.class/Task :logseq.class/Page}
                 (tag-idents conn plain-page))
              "Adds Task to a plain page with no Task-related class")

          (outliner-property/batch-set-property! conn [work-page] property-id value)
          (is (= #{:user.class/Work :logseq.class/Page}
                 (tag-idents conn work-page))
              "Does not add parent Task to a page tagged with a Task child class")

          (outliner-property/batch-set-property! conn [work-block] property-id value)
          (is (= #{:user.class/Work}
                 (tag-idents conn work-block))
              "Does not add parent Task to a block tagged with a Task child class"))))))

(deftest batch-set-property-rejects-private-built-in-entity
  (let [conn (db-test/create-conn)
        placeholder (d/entity @conn :logseq.property/empty-placeholder)
        prop (d/entity @conn :logseq.property/description)]
    (is (thrown-with-msg? js/Error #"Built-in.*can't be modified"
                          (db-test/silence-stderr
                           (outliner-property/batch-set-property! conn [(:db/id placeholder)] (:db/ident prop) "hacked"))))))

(deftest batch-remove-property!
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:C1 {}}
               :pages-and-blocks
               [{:page {:block/title "page1"}
                 :blocks [{:block/title "item 1" :build/properties {:logseq.property/order-list-type "number"}}
                          {:block/title "item 2" :build/properties {:logseq.property/order-list-type "number"}}]}]})
        block-ids (map #(-> (db-test/find-block-by-content @conn %) :block/uuid) ["item 1" "item 2"])
        _ (outliner-property/batch-remove-property! conn block-ids :logseq.property/order-list-type)
        updated-blocks (map #(db-test/find-block-by-content @conn %) ["item 1" "item 2"])]
    (is (= [nil nil]
           (map :logseq.property/order-list-type updated-blocks))
        "Property values are batch removed")

    (is (thrown-with-msg?
         js/Error
         #"Can't remove private"
         (outliner-property/batch-remove-property! conn [(:db/id (db-test/find-page-by-title @conn "page1"))] :block/tags)))

    (is (thrown-with-msg?
         js/Error
         #"Can't remove required"
         (outliner-property/batch-remove-property! conn [(:db/id (d/entity @conn :user.class/C1))] :logseq.property.class/extends)))))

(deftest batch-remove-property-rejects-private-built-in-entity
  (let [conn (db-test/create-conn)
        placeholder (d/entity @conn :logseq.property/empty-placeholder)
        prop (d/entity @conn :logseq.property/description)]
    (is (thrown-with-msg? js/Error #"Built-in.*can't be modified"
                          (db-test/silence-stderr
                           (outliner-property/batch-remove-property! conn [(:db/id placeholder)] (:db/ident prop)))))))

(deftest add-existing-values-to-closed-values!
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "b1" :build/properties {:num 1}}
                         {:block/title "b2" :build/properties {:num 2}}]}])
        values (map (fn [d] (:block/uuid (d/entity @conn (:v d)))) (d/datoms @conn :avet :user.property/num))
        _ (outliner-property/add-existing-values-to-closed-values! conn :user.property/num values)]
    (is (= [1 2]
           (map db-property/closed-value-content (:block/_closed-value-property (d/entity @conn :user.property/num)))))))

(deftest add-existing-generated-value-to-closed-values-reparents-to-property
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:user.property/reproducible-steps {:logseq.property/type :default
                                                               :db/cardinality :db.cardinality/many
                                                               :logseq.property/public? true}}
               :pages-and-blocks [{:page {:block/title "page1"}
                                   :blocks [{:block/title "target"}]}]})
        property (d/entity @conn :user.property/reproducible-steps)
        block (db-test/find-block-by-content @conn "target")
        block-uuid (:block/uuid block)]
    (outliner-property/batch-set-property! conn [block-uuid] :user.property/reproducible-steps ["Step 1"])
    (let [generated-value (first (:user.property/reproducible-steps (d/entity @conn [:block/uuid block-uuid])))
          value-uuid (:block/uuid generated-value)]
      (is (= (:db/id block) (:db/id (:block/parent generated-value))))

      (outliner-property/add-existing-values-to-closed-values! conn :user.property/reproducible-steps [value-uuid])
      (let [closed-value (d/entity @conn [:block/uuid value-uuid])]
        (is (= #{(:db/id property)}
               (set (map :db/id (:block/closed-value-property closed-value)))))
        (is (= (:db/id property) (:db/id (:block/parent closed-value))))
        (is (= (:db/id property) (:db/id (:block/page closed-value))))
        (is (= "Step 1" (db-property/closed-value-content closed-value)))

        (outliner-core/delete-blocks! conn [(d/entity @conn [:block/uuid block-uuid])] {})
        (is (some? (d/entity @conn [:block/uuid value-uuid])))))))

(deftest upsert-closed-value!
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:num {:build/closed-values [{:uuid (random-uuid) :value 2}]
                                  :logseq.property/type :number}}})]

    (testing "Add non-number choice shouldn't work"
      (is
       (thrown-with-msg?
        js/Error
        #"Can't convert"
        (outliner-property/upsert-closed-value! conn :user.property/num {:value "not a number"}))))

    (testing "Can't add existing choice"
      (is
       (thrown-with-msg?
        js/Error
        #"Closed value choice already exists"
        (outliner-property/upsert-closed-value! conn :user.property/num {:value 2}))))

    (testing "Add choice successfully"
      (let [_ (outliner-property/upsert-closed-value! conn :user.property/num {:value 3})
            b (first (d/q '[:find [(pull ?b [*]) ...] :where [?b :logseq.property/value 3]] @conn))]
        (is (ldb/closed-value? (d/entity @conn (:db/id b))))
        (is (= [2 3]
               (map db-property/closed-value-content (:block/_closed-value-property (d/entity @conn :user.property/num)))))))

    (testing "Update choice successfully"
      (let [b (first (d/q '[:find [(pull ?b [*]) ...] :where [?b :logseq.property/value 2]] @conn))
            _ (outliner-property/upsert-closed-value! conn :user.property/num {:id (:block/uuid b)
                                                                               :value 4
                                                                               :description "choice 4"})
            updated-b (d/entity @conn [:block/uuid (:block/uuid b)])]
        (is (= 4 (db-property/closed-value-content updated-b)))
        (is (= "choice 4" (db-property/property-value-content (:logseq.property/description updated-b))))))))

(deftest delete-closed-value!
  (let [closed-value-uuid (random-uuid)
        used-closed-value-uuid (random-uuid)
        conn (db-test/create-conn-with-blocks
              {:properties {:default {:build/closed-values [{:uuid closed-value-uuid :value "foo"}
                                                            {:uuid used-closed-value-uuid :value "bar"}]
                                      :logseq.property/type :default}}
               :pages-and-blocks
               [{:page {:block/title "page1"}
                 :blocks [{:block/title "b1" :user.property/default [:block/uuid used-closed-value-uuid]}]}]})
        _ (assert (:user.property/default (db-test/find-block-by-content @conn "b1")))
        property-id (:db/id (d/entity @conn :user.property/default))
        closed-value-id (:db/id (d/entity @conn [:block/uuid closed-value-uuid]))
        child-uuid (random-uuid)
        _ (d/transact! conn [{:block/uuid child-uuid
                              :block/title "closed value child"
                              :block/page property-id
                              :block/parent closed-value-id
                              :block/order "a0"}])
        _ (outliner-property/delete-closed-value! conn property-id [:block/uuid closed-value-uuid])]
    (is (nil? (d/entity @conn [:block/uuid closed-value-uuid])))
    (is (nil? (d/entity @conn [:block/uuid child-uuid])))
    (is (= [used-closed-value-uuid]
           (mapv :block/uuid (:block/_closed-value-property (d/entity @conn :user.property/default)))))))

(deftest class-add-property!
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:c1 {}}
               :properties {:p1 {:logseq.property/type :default}
                            :p2 {:logseq.property/type :default}}})
        _ (outliner-property/class-add-property! conn :user.class/c1 :user.property/p1)
        _ (outliner-property/class-add-property! conn :user.class/c1 :user.property/p2)]
    (is (= [:user.property/p1 :user.property/p2]
           (map :db/ident (:logseq.property.class/properties (d/entity @conn :user.class/c1)))))))

(deftest class-remove-property!
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:c1 {:build/class-properties [:p1 :p2]}}})
        _ (outliner-property/class-remove-property! conn :user.class/c1 :user.property/p1)]
    (is (= [:user.property/p2]
           (map :db/ident (:logseq.property.class/properties (d/entity @conn :user.class/c1)))))))

(deftest get-block-classes-properties
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:c1 {:build/class-properties [:p1]}
                         :c2 {:build/class-properties [:p2 :p3]}}
               :pages-and-blocks
               [{:page {:block/title "p1"}
                 :blocks [{:block/title "o1"
                           :build/tags [:c1 :c2]}]}]})
        block (db-test/find-block-by-content @conn "o1")]
    (is (= [:user.property/p1 :user.property/p2 :user.property/p3]
           (map :db/ident (:classes-properties (outliner-property/get-block-classes-properties @conn (:db/id block))))))))

(deftest property-with-other-position-default-bottom-rules
  (testing "explicit non-properties ui-position remains other-position"
    (is (true?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :user.property/p1
           :logseq.property/type :number
           :logseq.property/ui-position :block-left}))))

  (testing "number property without explicit ui-position defaults to bottom position"
    (is (true?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :user.property/p1
           :logseq.property/type :number}))))

  (testing "default property without closed values stays in normal property rows"
    (is (false?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :user.property/p1
           :logseq.property/type :default
           :property/closed-values []}))))

  (testing "default property with closed values is positioned in bottom row"
    (is (true?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :user.property/p1
           :logseq.property/type :default
           :property/closed-values [{:db/id 1}]}))))

  (testing "url property without explicit ui-position stays in normal property rows"
    (is (false?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :user.property/p1
           :logseq.property/type :url}))))

  (testing "explicit left/right ui-position remains in positioned rows"
    (is (true?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :user.property/p1
           :logseq.property/type :url
           :logseq.property/ui-position :block-left}))))

  (testing "explicit properties ui-position keeps property in normal property rows"
    (is (false?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :user.property/p1
           :logseq.property/type :number
           :logseq.property/ui-position :properties}))))

  (testing "many node property without explicit ui-position defaults to bottom position"
    (is (true?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :user.property/p1
           :logseq.property/type :node
           :db/cardinality :db.cardinality/many}))))

  (testing "bidirectional config property stays in normal property rows"
    (is (false?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :logseq.property.class/enable-bidirectional?
           :logseq.property/type :checkbox}))))

  (testing "tag properties and schema-related properties stay in normal property rows"
    (is (false?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :block/tags
           :logseq.property/type :class})))
    (is (false?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :logseq.property.class/properties
           :logseq.property/type :property})))
    (is (false?
         (outliner-property/property-with-other-position?
          nil
          {}
          {:db/ident :logseq.property/public?
           :logseq.property/type :checkbox}))))

  (testing "a schema property is part of the shared schema set"
    (is (contains? db-property/schema-properties :logseq.property/public?))))

(deftest get-block-positioned-properties-filters-non-public
  (let [conn (db-test/create-conn-with-blocks [])
        journal-class (d/entity @conn :logseq.class/Journal)
        positioned-properties (outliner-property/get-block-positioned-properties @conn (:db/id journal-class) :block-below)]
    (is (every? #(not (false? (:logseq.property/public? %))) positioned-properties))
    (is (not-any? #(= :logseq.property.journal/title-format (:db/ident %))
                  positioned-properties))))

(deftest get-block-positioned-properties-keeps-empty-inherited-tag-properties
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:authors {:logseq.property/type :node
                                      :db/cardinality :db.cardinality/many}}
               :classes {:Paper {:build/class-properties [:authors]}}
               :pages-and-blocks [{:page {:block/title "page1"}
                                   :blocks [{:block/title "paper1"
                                             :build/tags [:Paper]}]}]})
        paper1 (db-test/find-block-by-content @conn "paper1")
        positioned-properties (outliner-property/get-block-positioned-properties @conn (:db/id paper1) :block-below)
        positioned-idents (set (map :db/ident positioned-properties))]
    (is (contains? positioned-idents :user.property/authors))))

(deftest extends-cycle
  (testing "Fail when creating a cycle of extends"
    (let [conn (db-test/create-conn-with-blocks
                {:classes {:Class1 {}
                           :Class2 {}
                           :Class3 {}}})
          db @conn
          class1 (d/entity db :user.class/Class1)
          class2 (d/entity db :user.class/Class2)
          class3 (d/entity db :user.class/Class3)]
      (outliner-property/set-block-property! conn (:db/id class1) :logseq.property.class/extends (:db/id class2))
      (outliner-property/set-block-property! conn (:db/id class2) :logseq.property.class/extends (:db/id class3))
      (is (thrown-with-msg?
           js/Error
           #"Extends cycle"
           (outliner-property/set-block-property! conn (:db/id class3) :logseq.property.class/extends (:db/id class1)))
          "Extends cycle"))))

(deftest extends-redundant-direct-parent-cleanup
  (testing "Clean redundant direct parents from descendants when a class gets a new parent"
    (let [conn (db-test/create-conn-with-blocks
                {:classes {:A {}
                           :B {}
                           :C {:build/class-extends [:B]}
                           :D {:build/class-extends [:A :C]}}})
          b (d/entity @conn :user.class/B)]
      (outliner-property/set-block-property! conn
                                             (:db/id b)
                                             :logseq.property.class/extends
                                             (:db/id (d/entity @conn :user.class/A)))
      (is (= [:user.class/C]
             (:logseq.property.class/extends
              (db-test/readable-properties (d/entity @conn :user.class/D))))
          "D keeps only the nearest direct parent"))))

(deftest extends-redundant-cleanup-with-lookup-ref-parent
  (testing "Treat lookup refs as a single parent reference"
    (let [conn (db-test/create-conn-with-blocks
                {:classes {:A {}
                           :B {}
                           :C {:build/class-extends [:B]}
                           :D {:build/class-extends [:A :C]}}})]
      (outliner-property/set-block-property! conn
                                             (:db/id (d/entity @conn :user.class/B))
                                             :logseq.property.class/extends
                                             [:db/ident :user.class/A])
      (is (= [:user.class/A]
             (:logseq.property.class/extends
              (db-test/readable-properties (d/entity @conn :user.class/B))))
          "B uses the lookup ref as one parent")
      (is (= [:user.class/C]
             (:logseq.property.class/extends
              (db-test/readable-properties (d/entity @conn :user.class/D))))
          "D removes the direct parent inherited through C"))))

(deftest extends-redundant-cleanup-with-keyword-vector-parents
  (testing "Treat a vector of class idents as multiple parents"
    (let [conn (db-test/create-conn-with-blocks
                {:classes {:A {}
                           :B {}
                           :C {:build/class-extends [:A]}
                           :D {:build/class-extends [:A :B]}}})]
      (outliner-property/batch-set-property! conn
                                             [(:db/id (d/entity @conn :user.class/B))]
                                             :logseq.property.class/extends
                                             [:user.class/A :user.class/C])
      (is (= [:user.class/C]
             (:logseq.property.class/extends
              (db-test/readable-properties (d/entity @conn :user.class/B))))
          "B keeps only the nearest parent")
      (is (= [:user.class/B]
             (:logseq.property.class/extends
              (db-test/readable-properties (d/entity @conn :user.class/D))))
          "D removes the direct parent inherited through B"))))

(deftest extends-redundant-direct-parent-cleanup-for-root-reset
  (testing "Clean descendant Root parents when an ancestor is reset to Root"
    (let [conn (db-test/create-conn-with-blocks
                {:classes {:B {}
                           :C {:build/class-extends [:B]}
                           :D {:build/class-extends [:logseq.class/Root :C]}}})]
      (outliner-property/set-block-property! conn
                                             (:db/id (d/entity @conn :user.class/B))
                                             :logseq.property.class/extends
                                             :logseq.class/Root)
      (is (= [:user.class/C]
             (:logseq.property.class/extends
              (db-test/readable-properties (d/entity @conn :user.class/D))))
          "D removes the direct Root parent inherited through C"))))

(deftest delete-property-value!
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:C1 {}
                         :C2 {}
                         :C3 {:build/class-extends [:C1 :C2]}}})]
    (outliner-property/delete-property-value! conn :user.class/C3 :logseq.property.class/extends
                                              (:db/id (d/entity @conn :user.class/C2)))
    (is (= [:user.class/C1]
           (:logseq.property.class/extends (db-test/readable-properties (d/entity @conn :user.class/C3))))
        "Specific property value is deleted")

    (outliner-property/delete-property-value! conn :user.class/C3 :logseq.property.class/extends
                                              (:db/id (d/entity @conn :user.class/C1)))
    (is (= [:logseq.class/Root]
           (:logseq.property.class/extends (db-test/readable-properties (d/entity @conn :user.class/C3))))
        "Extends property is restored back to Root")))

(deftest extends-ignores-root-parent-addition
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:Parent {}
                         :Child {}}})
        child-id (:db/id (d/entity @conn :user.class/Child))
        parent-id (:db/id (d/entity @conn :user.class/Parent))
        root-id (:db/id (d/entity @conn :logseq.class/Root))
        extends-idents (fn []
                         (:logseq.property.class/extends
                          (db-test/readable-properties (d/entity @conn :user.class/Child))))]
    (testing "A class with no other parent still extends Root internally"
      (is (= [:logseq.class/Root] (extends-idents))))

    (testing "Setting Extends to another class retracts Root"
      (outliner-property/batch-set-property! conn [child-id] :logseq.property.class/extends parent-id)
      (is (= [:user.class/Parent] (extends-idents))))

    (testing "Adding Root to a class with another parent is ignored"
      (outliner-property/batch-set-property! conn [child-id] :logseq.property.class/extends root-id)
      (is (= [:user.class/Parent] (extends-idents))
          "Root Tag is not added alongside another parent"))))
