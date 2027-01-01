(ns logseq.db.frontend.query-lookup-test
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [logseq.db.frontend.query-lookup :as query-lookup]
            [logseq.db.test.helper :as db-test]))

(defn- make-db
  [n-nodes n-filler]
  (let [conn (d/create-conn {:name {:db/unique :db.unique/identity}
                             :tag {:db/index true}
                             :label {:db/index true}
                             :class {:db/valueType :db.type/ref
                                     :db/index true}})
        nodes (mapv (fn [i]
                      (cond-> {:db/id (- (inc i))
                               :tag :node
                               :name (str "n" i)}
                        (even? i) (assoc :label (str "name" i))))
                    (range n-nodes))
        filler (mapv (fn [i]
                       {:db/id (- (+ 1000 i))
                        :tag :item
                        :name (str "f" i)
                        :label (str "v" i)})
                     (range n-filler))]
    (d/transact! conn (into [{:db/id -900 :db/ident :Property}
                             {:db/id -901 :db/ident :label :class -900}]
                            (concat nodes filler)))
    @conn))

(def q-d
  '[:find ?n ?nm
    :where
    [?n :tag :node]
    [?p :db/ident :label]
    [?p :db/ident ?a]
    [?n ?a ?nm]])

(def q-c
  '[:find ?n ?nm
    :where
    [?n :tag :node]
    [?p :db/ident :label]
    [?p :db/ident ?a]
    (or-join [?n ?nm ?a]
             (and [?n ?a ?nm])
             (and (not-join [?n ?a]
                            [?n ?a _])
                  [?n :name ?nm]))])

(def q-f
  '[:find ?n ?nm
    :where
    [?n :tag :node]
    (or-join [?n ?nm]
             (and [?n :label ?nm])
             (and (not [?n :label])
                  [?n :name ?nm]))])

(def q-e
  '[:find ?n ?nm
    :where
    [?n :tag :node]
    [?pc :db/ident :Property]
    (or-join [?n ?nm ?pc]
             (and [?p :class ?pc]
                  [?p :db/ident ?a]
                  [?n ?a ?nm])
             (and (not-join [?n ?pc]
                            [?p :class ?pc]
                            [?p :db/ident ?a]
                            [?n ?a _])
                  [?n :name ?nm]))])

(defn- access-count
  [db query q-fn]
  (let [n (atom 0)
        fdb (d/filter db (fn [_ _] (swap! n inc) true))]
    {:result (q-fn query fdb)
     :accesses @n}))

(deftest or-join-outer-bound-attr-matches-literal-ident
  (let [db (make-db 34 80)
        f-result (d/q q-f db)
        c-result (query-lookup/q q-c db)
        e-result (query-lookup/q q-e db)
        f-opt (query-lookup/q q-f db)]
    (is (= 34 (count f-result)))
    (is (= f-result c-result)
        "or-join with outer-bound ?a matches literal ident")
    (is (= f-result e-result)
        "or-join with derived ?a matches literal ident")
    (is (= f-result f-opt)
        "rewritten literal-ident query stays equivalent")))

(deftest or-join-outer-bound-attr-does-not-scan-filler
  (let [small (make-db 34 20)
        large (make-db 34 400)
        raw-c-small (access-count small q-c d/q)
        raw-c-large (access-count large q-c d/q)
        opt-c-small (access-count small q-c query-lookup/q)
        opt-c-large (access-count large q-c query-lookup/q)
        opt-e-small (access-count small q-e query-lookup/q)
        opt-e-large (access-count large q-e query-lookup/q)
        opt-f-small (access-count small q-f query-lookup/q)
        opt-f-large (access-count large q-f query-lookup/q)]
    (testing "unpatched DataScript scans grow with filler"
      (is (> (:accesses raw-c-large) (* 3 (:accesses raw-c-small)))
          "raw or-join with bound ?a scales with graph size"))
    (testing "rewritten queries stay near node-sized"
      (is (= (:result opt-c-small) (:result opt-c-large)))
      (is (< (:accesses opt-c-large) (* 2 (:accesses opt-c-small)))
          "optimized C does not scale with filler")
      (is (< (:accesses opt-e-large) (* 2 (:accesses opt-e-small)))
          "optimized E does not scale with filler")
      (is (< (:accesses opt-f-large) (* 2 (:accesses opt-f-small)))
          "optimized F does not scale with filler")
      (is (< (:accesses opt-c-large) (:accesses raw-c-large))
          "optimized C accesses fewer datoms than raw DataScript"))))

(deftest top-level-bound-attr-does-not-scan-filler
  (let [small (make-db 34 20)
        large (make-db 34 400)
        raw-large (access-count large q-d d/q)
        opt-small (access-count small q-d query-lookup/q)
        opt-large (access-count large q-d query-lookup/q)]
    (is (= 17 (count (:result opt-large))))
    (is (= (:result opt-small) (:result opt-large)))
    (is (< (:accesses opt-large) (* 2 (:accesses opt-small)))
        "top-level bound ?a uses per-entity lookup")
    (is (< (:accesses opt-large) (:accesses raw-large)))))

(deftest or-join-cardinality-many-keeps-all-values
  (let [conn (d/create-conn {:aka {:db/cardinality :db.cardinality/many}
                             :tag {:db/index true}})
        _ (d/transact! conn [{:db/id -1 :db/ident :aka}
                             {:db/id 1 :tag :node :aka ["red" "blue"]}
                             {:db/id 2 :tag :node :aka ["green"]}
                             {:db/id 3 :tag :item :aka ["ignored"]}])
        db @conn
        result (query-lookup/q
                '[:find ?n ?v
                  :where
                  [?n :tag :node]
                  [?p :db/ident :aka]
                  [?p :db/ident ?a]
                  (or-join [?n ?v ?a]
                           [?n ?a ?v]
                           [?n :aka ?v])]
                db)
        by-e (group-by first result)]
    (is (= #{"red" "blue"} (set (map second (get by-e 1))))
        "card-many lookup returns every value, not only the first")
    (is (= #{"green"} (set (map second (get by-e 2)))))))

(deftest db-graph-or-join-property-fallback
  (let [node-blocks (mapv (fn [i]
                            (cond-> {:block/title (str "n" i)
                                     :build/tags [:node]}
                              (even? i) (assoc :build/properties {:label (str "name" i)})))
                          (range 10))
        filler (mapv (fn [i]
                       {:block/title (str "f" i)
                        :build/tags [:item]
                        :build/properties {:label (str "v" i)}})
                     (range 40))
        conn (db-test/create-conn-with-blocks
              {:properties {:label {:logseq.property/type :default}}
               :classes {:node {}
                         :item {}}
               :pages-and-blocks
               [{:page {:block/title "P"}
                 :blocks (into node-blocks filler)}]})
        db @conn
        q-lit '[:find ?n ?nm
                :where
                [?t :block/title "node"]
                [?n :block/tags ?t]
                (or-join [?n ?nm]
                         (and [?n :user.property/label ?v]
                              [?v :block/title ?nm])
                         (and (not [?n :user.property/label])
                              [?n :block/title ?nm]))]
        q-bound '[:find ?n ?nm
                  :where
                  [?t :block/title "node"]
                  [?n :block/tags ?t]
                  [?p :block/title "label"]
                  [?p :db/ident ?a]
                  (or-join [?n ?nm ?a]
                           (and [?n ?a ?v]
                                [?v :block/title ?nm])
                           (and (not-join [?n ?a]
                                          [?n ?a _])
                                [?n :block/title ?nm]))]
        q-derived '[:find ?n ?nm
                    :where
                    [?t :block/title "node"]
                    [?n :block/tags ?t]
                    [?pc :db/ident :logseq.class/Property]
                    (or-join [?n ?nm ?pc]
                             (and [?p :block/title "label"]
                                  [?p :block/tags ?pc]
                                  [?p :db/ident ?a]
                                  [?n ?a ?v]
                                  [?v :block/title ?nm])
                             (and (not-join [?n ?pc]
                                            [?p :block/title "label"]
                                            [?p :block/tags ?pc]
                                            [?p :db/ident ?a]
                                            [?n ?a _])
                                  [?n :block/title ?nm]))]
        lit (query-lookup/q q-lit db)
        bound (query-lookup/q q-bound db)
        derived (query-lookup/q q-derived db)
        names (into #{} (map second) bound)]
    (is (= 10 (count lit)))
    (is (= lit bound))
    (is (= lit derived))
    (is (contains? names "name0"))
    (is (contains? names "n1"))))

(defn- raw=rewritten
  [db query]
  (is (= (d/q query db) (query-lookup/q query db))
      (str "rewritten query matches DataScript for " query)))

(deftest rewrite-preserves-datascript-pattern-semantics)
  (testing "ref ident values still resolve"
    (let [conn (d/create-conn {:name {}
                               :tag {:db/valueType :db.type/ref
                                     :db/cardinality :db.cardinality/many}})
          _ (d/transact! conn [{:db/id -1 :db/ident :Task}
                               {:db/id 1 :name "do it" :tag -1}
                               {:db/id 2 :name "plain"}])
          db @conn
          q '[:find ?name
              :where
              [?b :name ?name]
              [?b :tag :Task]]]
      (raw=rewritten db q)
      (is (= #{["do it"]} (query-lookup/q q db)))))

  (testing "repeated vars unify instead of rebinding"
    (let [conn (d/create-conn {:name {}
                               :page {:db/valueType :db.type/ref}
                               :parent {:db/valueType :db.type/ref}})
          _ (d/transact! conn [{:db/id 1 :name "page"}
                               {:db/id 2 :name "top" :page 1 :parent 1}
                               {:db/id 3 :name "nested" :page 1 :parent 2}])
          db @conn
          q '[:find ?name
              :where
              [?b :page ?page]
              [?b :parent ?page]
              [?b :name ?name]]]
      (raw=rewritten db q)
      (is (= #{["top"]} (query-lookup/q q db))
          "nested blocks whose parent is not the page are excluded")))

  (testing "or-join can bind its own entity var"
    (let [conn (d/create-conn {:name {}})
          _ (d/transact! conn [{:db/id 1 :name "First"}
                               {:db/id 2 :name "Second"}
                               {:db/id 3 :name "Other"}])
          db @conn
          q '[:find ?b ?name
              :where
              (or-join [?b]
                       [?b :name "First"]
                       [?b :name "Second"])
              [?b :name ?name]]]
      (raw=rewritten db q)
      (is (= #{[1 "First"] [2 "Second"]} (query-lookup/q q db)))))

  (testing "already-bound value unifies with bound-attr lookup"
    (let [db (make-db 6 0)
          q '[:find ?n ?nm
              :where
              [?n :tag :node]
              [?n :name ?nm]
              [?p :db/ident :label]
              [?p :db/ident ?a]
              (or-join [?n ?nm ?a]
                       [?n ?a ?nm])]]
      (raw=rewritten db q)
      (is (empty? (query-lookup/q q db))
          "label values do not overwrite the outer name binding")))

  (testing "DB graph tag ident on a bound entity"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "P"}
                   :blocks [{:block/title "do it" :build/tags [:logseq.class/Task]}
                            {:block/title "plain"}]}]})
          db @conn
          q '[:find ?title
              :where
              [?b :block/title ?title]
              [?b :block/tags :logseq.class/Task]]]
      (raw=rewritten db q)
      (is (contains? (into #{} (map first) (query-lookup/q q db)) "do it")))))
