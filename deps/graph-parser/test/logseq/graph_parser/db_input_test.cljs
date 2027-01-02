(ns logseq.graph-parser.db-input-test
  (:require [cljs.test :refer [deftest is testing]]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.graph-parser.db-input :as db-input]))

(def ^:private query-destructuring-title
  "(for [[t]] [:span t])")

(def ^:private query-slash-destructuring-title
  "(for [[a b] xs] [:span (/ a b)])]]")

(def ^:private advanced-query-view-title
  "{:query [:find ?t :where [?b :block/title ?t]]\n :view (fn [rows] [:div (for [[t] (take 3 rows)] [:span t])])}")

(defn- parse
  [block]
  (db-input/parse-block-input
   block
   {:repo "logseq_db_query-ref-test"
    :user-config {}
    :date-formatter date-time-util/default-journal-title-formatter
    :cached-refs []
    :resolve-refs (fn [refs _ast _tags] refs)}))

(defn- page-ref-titles
  [block]
  (into #{} (keep :block/title) (:block/refs block)))

(deftest parse-block-input-extracts-page-refs-from-ordinary-prose
  (let [result (parse {:block/title query-destructuring-title})]
    (is (contains? (page-ref-titles result) "t")
        "Clojure destructuring in ordinary block text is parsed as a page ref")))

(deftest parse-block-input-skips-page-refs-on-query-property-values
  (testing "simple query value blocks do not create refs from [[destructuring]]"
    (doseq [title [query-destructuring-title
                   query-slash-destructuring-title
                   advanced-query-view-title]]
      (let [result (parse {:block/title title
                           :logseq.property/created-from-property {:db/ident :logseq.property/query}})]
        (is (= title (:block/title result))
            "Query value text is stored as code, not rewritten to id refs")
        (is (empty? (page-ref-titles result))
            "Query value [[...]] is not extracted as page refs"))))

  (testing "simple query page-ref syntax stays as page names"
    (let [title "(page [[Home]])"
          result (parse {:block/title title
                         :logseq.property/created-from-property :logseq.property/query})]
      (is (= title (:block/title result)))
      (is (not (contains? (page-ref-titles result) "Home")))))

  (testing "code display-type query values also skip extraction"
    (let [result (parse {:block/title query-destructuring-title
                         :logseq.property.node/display-type :code
                         :logseq.property/created-from-property {:db/ident :logseq.property/query}})]
      (is (= query-destructuring-title (:block/title result)))
      (is (empty? (page-ref-titles result)))))

  (testing "existing page filters stay bound without creating new pages"
    (let [home-uuid #uuid "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
          title "(and [[Home]] \"follow up\")"
          result (db-input/parse-block-input
                  {:block/title title
                   :logseq.property/created-from-property {:db/ident :logseq.property/query}}
                  {:repo "logseq_db_query-ref-test"
                   :user-config {}
                   :date-formatter date-time-util/default-journal-title-formatter
                   :cached-refs [{:block/uuid home-uuid :block/title "Home"}]
                   :resolve-refs (fn [refs _ast _tags] refs)})]
      (is (= (str "(and [[" home-uuid "]] \"follow up\")")
             (:block/title result)))
      (is (= #{home-uuid} (into #{} (map :block/uuid) (:block/refs result)))))))
