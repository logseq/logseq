(ns logseq.db.frontend.rules-test
  (:require [logseq.test-text :refer [sample]]
            [clojure.walk :as walk]
            [cljs.test :refer [deftest is testing are]]
            [datascript.core :as d]
            [logseq.db.frontend.rules :as rules]
            [logseq.db.test.helper :as db-test]))

(defn q-with-rules [query db]
  ;; query assumes no :in given
  (d/q (into query [:in '$ '%])
       db
       (rules/extract-rules rules/db-query-dsl-rules)))

(deftest get-full-deps
  (let [property-value-deps #{:ref->val :class-extends :class-instance :object-has-class-property :property-missing-value :ref-property-value :ref-property-value-with-default}
        property-deps (conj property-value-deps :ref-property-with-default)
        task-deps (conj property-deps :task)
        priority-deps (conj property-deps :priority)
        task-priority-deps (into priority-deps task-deps)]
    (are [x y] (= y (#'rules/get-full-deps x rules/rules-dependencies))
      [:ref-property-value-with-default] property-value-deps
      [:ref-property-with-default] property-deps
      [:task] task-deps
      [:priority] priority-deps
      [:task :priority] task-priority-deps)))

(defn- property-query [query db]
  ;; These quoted Datalog forms use string literals for fixture titles and values.
  (q-with-rules (walk/postwalk #(if (string? %) (sample %) %) query) db))

(deftest has-property-rule
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:foo {:logseq.property/type :default}
                            :foo2 {:logseq.property/type :default}}
               :pages-and-blocks
               [{:page {:block/title (sample "Page1")
                        :build/properties {:foo (sample "bar")}}}]})]

    (is (= [(sample "Page1")]
           (->> (property-query '[:find (pull ?b [:block/title]) :where (has-property ?b :user.property/foo)]
                              @conn)
                (map (comp :block/title first))))
        "has-property returns result when block has property")
    (is (= []
           (->> (property-query '[:find (pull ?b [:block/title]) :where (has-property ?b :user.property/foo2)]
                              @conn)
                (map (comp :block/title first))))
        "has-property returns no result when block doesn't have property")
    (is (= [:block/tags :user.property/foo]
           (property-query '[:find [?p ...]
                           :where (has-property ?b ?p) [?b :block/title "Page1"]]
                         @conn))
        "has-property can bind to property arg")))

(deftest ref-property-rule
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:foo {:logseq.property/type :default}
                            :foo2 {:logseq.property/type :default}
                            :number-many {:logseq.property/type :number
                                          :db/cardinality :many}
                            :page-many {:logseq.property/type :node
                                        :db/cardinality :many}}
               :pages-and-blocks
               [{:page {:block/title (sample "Page1")
                        :build/properties {:foo (sample "bar") :number-many #{5 10} :page-many #{[:build/page {:block/title (sample "Page A")}]}}}}
                {:page {:block/title (sample "Page A")
                        :build/properties {:foo (sample "bar A")}}}]})]
    (testing "cardinality :one property"
      (is (= [(sample "Page1")]
             (->> (property-query '[:find (pull ?b [:block/title]) :where (ref-property ?b :user.property/foo "bar")]
                                @conn)
                  (map (comp :block/title first))))
          "property returns result when page has property")
      (is (= []
             (->> (property-query '[:find (pull ?b [:block/title]) :where (ref-property ?b :user.property/foo "baz")]
                                @conn)
                  (map (comp :block/title first))))
          "property returns no result when page doesn't have property value")
      (is (= #{:user.property/foo}
             (->> (property-query '[:find [?p ...]
                                  :where (ref-property ?b ?p "bar") [?b :block/title "Page1"]]
                                @conn)
                  set))
          "property can bind to property arg with bound property value"))

    (testing "cardinality :many property"
      (is (= [(sample "Page1")]
             (->> (property-query '[:find (pull ?b [:block/title]) :where (ref-property ?b :user.property/number-many 5)]
                                @conn)
                  (map (comp :block/title first))))
          "property returns result when page has property")
      (is (= []
             (->> (property-query '[:find (pull ?b [:block/title]) :where (ref-property ?b :user.property/number-many 20)]
                                @conn)
                  (map (comp :block/title first))))
          "property returns no result when page doesn't have property value")
      (is (= #{:user.property/number-many}
             (->> (property-query '[:find [?p ...]
                                  :where (ref-property ?b ?p 5) [?b :block/title "Page1"]]
                                @conn)
                  set))
          "property can bind to property arg with bound property value"))

    ;; NOTE: Querying a ref's name is different than before and requires more than just the rule
    (testing ":ref property"
      (is (= [(sample "Page1")]
             (->> (property-query '[:find (pull ?b [:block/title])
                                  :where (ref-property ?b :user.property/page-many "Page A")]
                                @conn)
                  (map (comp :block/title first))))
          "property returns result when page has property")
      (is (= []
             (->> (property-query '[:find (pull ?b [:block/title])
                                  :where [?b :user.property/page-many ?pv] [?pv :block/title "Page B"]]
                                @conn)
                  (map (comp :block/title first))))
          "property returns no result when page doesn't have property value"))

    (testing "bindings with property value"
      (is (= #{:user.property/foo :user.property/number-many :user.property/page-many :block/tags}
             (->> (property-query '[:find [?p ...]
                                  :where (ref-property ?b ?p _) [?b :block/title "Page1"]]
                                @conn)
                  set))
          "property can bind to property arg with unbound property value")
      (is (= #{[:user.property/number-many 10]
               [:user.property/number-many 5]
               [:user.property/foo (sample "bar")]
               [:user.property/page-many (sample "Page A")]
               [:block/tags "Page"]}
             (->> (property-query '[:find ?p ?val
                                  :where (ref-property ?b ?p ?val) [?b :block/title "Page1"]]
                                @conn)
                  set))
          "property can bind to property and property value args")
      (is (= #{(sample "Page1")}
             (->> (property-query '[:find (pull ?b [:block/title])
                                  :where
                                  [?b :user.property/page-many ?pv]
                                  (ref-property ?pv :user.property/foo "bar A")]
                                @conn)
                  (map (comp :block/title first))
                  set))
          "property can be used multiple times to query a property value's property"))))

(deftest property-rule
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:foo {:logseq.property/type :default}
                            :foo2 {:logseq.property/type :default}
                            :number-many {:logseq.property/type :number
                                          :db/cardinality :many}
                            :page-many {:logseq.property/type :node
                                        :db/cardinality :many}}
               :pages-and-blocks
               [{:page {:block/title (sample "Page1")
                        :build/properties {:foo (sample "bar") :number-many #{5 10} :page-many #{[:build/page {:block/title (sample "Page A")}]}}}}
                {:page {:block/title (sample "Page A")
                        :build/properties {:foo (sample "bar A")}}}]})]
    (testing "cardinality :one property"
      (is (= [(sample "Page1")]
             (->> (property-query '[:find (pull ?b [:block/title]) :where (property ?b :user.property/foo "bar")]
                                @conn)
                  (map (comp :block/title first))))
          "property returns result when page has property")
      (is (= []
             (->> (property-query '[:find (pull ?b [:block/title]) :where (property ?b :user.property/foo "baz")]
                                @conn)
                  (map (comp :block/title first))))
          "property returns no result when page doesn't have property value")
      (is (= #{:user.property/foo}
             (->> (property-query '[:find [?p ...]
                                  :where (property ?b ?p "bar") [?b :block/title "Page1"]]
                                @conn)
                  set))
          "property can bind to property arg with bound property value"))

    (testing "cardinality :many property"
      (is (= [(sample "Page1")]
             (->> (property-query '[:find (pull ?b [:block/title]) :where (property ?b :user.property/number-many 5)]
                                @conn)
                  (map (comp :block/title first))))
          "property returns result when page has property")
      (is (= []
             (->> (property-query '[:find (pull ?b [:block/title]) :where (property ?b :user.property/number-many 20)]
                                @conn)
                  (map (comp :block/title first))))
          "property returns no result when page doesn't have property value")
      (is (= #{:user.property/number-many}
             (->> (property-query '[:find [?p ...]
                                  :where (property ?b ?p 5) [?b :block/title "Page1"]]
                                @conn)
                  set))
          "property can bind to property arg with bound property value"))

    ;; NOTE: Querying a ref's name is different than before and requires more than just the rule
    (testing ":ref property"
      (is (= [(sample "Page1")]
             (->> (property-query '[:find (pull ?b [:block/title])
                                  :where (property ?b :user.property/page-many "Page A")]
                                @conn)
                  (map (comp :block/title first))))
          "property returns result when page has property")
      (is (= []
             (->> (property-query '[:find (pull ?b [:block/title])
                                  :where [?b :user.property/page-many ?pv] [?pv :block/title "Page B"]]
                                @conn)
                  (map (comp :block/title first))))
          "property returns no result when page doesn't have property value"))

    (testing "bindings with property value"
      (is (= #{:user.property/foo :user.property/number-many :user.property/page-many :block/tags}
             (->> (property-query '[:find [?p ...]
                                  :where (property ?b ?p _) [?b :block/title "Page1"]]
                                @conn)
                  set))
          "property can bind to property arg with unbound property value")
      (is (= #{[:user.property/number-many 10]
               [:user.property/number-many 5]
               [:user.property/foo (sample "bar")]
               [:user.property/page-many (sample "Page A")]
               [:block/tags "Page"]}
             (->> (property-query '[:find ?p ?val
                                  :where (property ?b ?p ?val) [?b :block/title "Page1"]]
                                @conn)
                  set))
          "property can bind to property and property value args")
      (is (= #{(sample "Page1")}
             (->> (property-query '[:find (pull ?b [:block/title])
                                  :where
                                  [?b :user.property/page-many ?pv]
                                  (property ?pv :user.property/foo "bar A")]
                                @conn)
                  (map (comp :block/title first))
                  set))
          "property can be used multiple times to query a property value's property"))))

(deftest tags-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title (sample "Page1")
                        :build/tags [:Person]}}
                {:page {:block/title (sample "Page2")
                        :build/tags [:Person]}}
                {:page {:block/title (sample "Page3")
                        :build/tags [:Employee]}}]})
        person-eid (:db/id (d/entity @conn :user.class/Person))]
    (d/transact! conn [{:db/ident :user.class/Employee
                        :logseq.property.class/extends :user.class/Person}])
    (testing "tags query with eid"
      (is (= #{(sample "Page1") (sample "Page2") (sample "Page3")}
             (->> (d/q
                   '[:find (pull ?b [:block/title])
                     :in $ % ?tag-ids
                     :where (tags ?b ?tag-ids)]
                   @conn
                   (rules/extract-rules rules/db-query-dsl-rules)
                   #{person-eid})
                  (map (comp :block/title first))
                  set))))
    (testing "tags query with db/ident"
      (is (= #{(sample "Page1") (sample "Page2") (sample "Page3")}
             (->> (q-with-rules '[:find (pull ?b [:block/title]) :where (tags ?b #{:user.class/Person})]
                                @conn)
                  (map (comp :block/title first))
                  set))))
    (testing "tags query with block/title"
      (is (= #{(sample "Page1") (sample "Page2") (sample "Page3")}
             (->> (q-with-rules '[:find (pull ?b [:block/title]) :where (tags ?b #{"Person"})]
                                @conn)
                  (map (comp :block/title first))
                  set))))))

(deftest task-and-priority-rules
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Page1"}
                 :blocks [{:block/title (sample "doing task")
                           :build/tags [:logseq.class/Task]
                           :build/properties {:logseq.property/status :logseq.property/status.doing}}
                          {:block/title (sample "review task")
                           :build/tags [:logseq.class/Task]
                           :build/properties {:logseq.property/status :logseq.property/status.in-review}}
                          {:block/title (sample "waiting task")
                           :build/tags [:logseq.class/Task]
                           :build/properties {:logseq.property/status [:build/page {:block/title "QA Ready"}]}}
                          {:block/title (sample "urgent task")
                           :build/properties {:logseq.property/priority [:build/page {:block/title "Very High"}]}}]}]})
        titles (fn [q] (->> (q-with-rules q @conn)
                            (map (comp :block/title first))))]
    (testing "task rule accepts capitalized sets from direct callers (e.g. journal queries)"
      (is (= [(sample "doing task")]
             (titles '[:find (pull ?b [:block/title]) :where (task ?b #{"Doing"})]))))
    (testing "task rule accepts lowercase sets produced by the DSL"
      (is (= [(sample "doing task")]
             (titles '[:find (pull ?b [:block/title]) :where (task ?b #{"doing"})])))
      (is (= [(sample "review task")]
             (titles '[:find (pull ?b [:block/title]) :where (task ?b #{"in review"})]))))
    (testing "task rule matches custom mixed-case values exactly and lowercased"
      (is (= [(sample "waiting task")]
             (titles '[:find (pull ?b [:block/title]) :where (task ?b #{"QA Ready"})])))
      (is (= [(sample "waiting task")]
             (titles '[:find (pull ?b [:block/title]) :where (task ?b #{"qa ready"})]))))
    (testing "priority rule"
      (is (= [(sample "urgent task")]
             (titles '[:find (pull ?b [:block/title]) :where (priority ?b #{"Very High"})])))
      (is (= [(sample "urgent task")]
             (titles '[:find (pull ?b [:block/title]) :where (priority ?b #{"very high"})]))))))
