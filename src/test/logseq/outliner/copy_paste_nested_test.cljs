(ns logseq.outliner.copy-paste-nested-test
  (:require [cljs.test :refer [deftest is testing]]
            [clojure.test.check :as tc]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop :include-macros true]
            [datascript.core :as d]
            [datascript.impl.entity :as de]
            [frontend.handler.editor :as editor]
            [frontend.worker.pipeline :as worker-pipeline]
            [frontend.worker.plain-value :as worker-plain]
            [logseq.db :as ldb]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.core :as outliner-core]))

(defn- entity-or-ref-map?
  [v]
  (or (de/entity? v)
      (and (map? v) (or (:db/id v) (:block/uuid v)))))

(defn- clipboard-block
  [block]
  (-> (into {:db/id (:db/id block)
             :block/uuid (:block/uuid block)}
            (map (fn [k]
                   [k (let [v (get block k)]
                        (cond
                          (entity-or-ref-map? v)
                          [:block/uuid (:block/uuid v)]
                          (and (coll? v) (seq v) (every? entity-or-ref-map? v))
                          (set (map (fn [item] [:block/uuid (:block/uuid item)]) v))
                          :else
                          v))]))
            (keys block))))

(defn- outline-child-titles
  [block]
  (->> (ldb/sort-by-order (:block/_parent block))
       (remove :logseq.property/created-from-property)
       (mapv :block/title)))

(deftest copy-paste-does-not-steal-live-children
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "source"}
                :blocks [{:block/title "parent"
                          :build/children [{:block/title "child"}]}]}
               {:page {:block/title "dest"}
                :blocks [{:block/title ""}]}])
        parent (db-test/find-block-by-content @conn "parent")
        parent-uuid (:block/uuid parent)
        copied (mapv clipboard-block
                     (ldb/get-block-and-children @conn parent-uuid
                                                 {:include-property-block? true}))
        target (db-test/find-block-by-content @conn "")]
    (outliner-core/insert-blocks! conn copied target
                                  {:sibling? true
                                   :keep-uuid? true
                                   :replace-empty-target? true
                                   :outliner-op :paste})
    (let [original (d/entity @conn [:block/uuid parent-uuid])]
      (is (= ["child"] (outline-child-titles original))
          "Pasting a copied tree must not move the original child"))))

(deftest paste-page-entity-links-to-existing-page
  (testing "Pasting a copied page entity (e.g. a dragged embed node) links to the
            existing page instead of creating a duplicate page with the same name."
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "PageA"}
                  :blocks [{:block/title "a-child"}]}
                 {:page {:block/title "PageB"}
                  :blocks [{:block/title "target"}]}])
          page-a (ldb/get-page @conn "pagea")
          copied [(clipboard-block page-a)]
          target (db-test/find-block-by-content @conn "target")]
      (outliner-core/insert-blocks! conn copied target
                                    {:sibling? true
                                     :outliner-op :paste})
      (is (= [(:db/id page-a)]
             (d/q '[:find [?e ...] :where [?e :block/name "pagea"]] @conn))
          "Paste must not create a second page entity with the same name")
      (let [target' (d/entity @conn (:db/id target))
            siblings (ldb/sort-by-order (:block/_parent (:block/parent target')))
            pasted (first (filter :block/link siblings))]
        (is (some? pasted) "Pasted node should be a link node")
        (is (= (:db/id page-a) (:db/id (:block/link pasted))))))))

(defn- copy-ref-tree-preserved?
  [formats page-title]
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title page-title}}
               {:page {:block/title "source"}
                :blocks [{:block/title "parent"
                          :build/children (mapv (fn [i] {:block/title (str i)}) (range (count formats)))}]}
               {:page {:block/title "dest"}
                :blocks [{:block/title "target"}]}])
        page (ldb/get-page @conn page-title)
        parent (db-test/find-block-by-content @conn "parent")
        target (db-test/find-block-by-content @conn "target")
        children (ldb/sort-by-order (:block/_parent parent))
        titles (mapv (fn [i marker]
                       (str marker i " [[" (:block/uuid page) "]]?" marker))
                     (range) formats)]
    (d/transact! conn (mapv (fn [child title]
                              {:db/id (:db/id child) :block/title title :block/refs [(:db/id page)]})
                            children titles))
    (let [tree (ldb/get-block-and-children @conn (:block/uuid parent))
          copied (#'editor/blocks-for-clipboard (mapv #(worker-plain/entity-forward-map @conn % {}) tree))]
      (with-redefs [ldb/*transact-pipeline-fn (atom worker-pipeline/transact-pipeline)]
        (outliner-core/insert-blocks! conn copied target {:sibling? true :outliner-op :paste
                                                         :ordered-list? false :keep-uuid? false}))
      (let [roots (filter #(= "parent" (:block/title %))
                          (:block/_parent (ldb/get-page @conn "dest")))
            pasted (ldb/sort-by-order (:block/_parent (first roots)))
            backlinks (:block/_refs (d/entity @conn (:db/id page)))]
        (and (= 1 (count roots))
             (= titles (mapv :block/raw-title pasted))
             (= (* 2 (count formats)) (count backlinks))
             (= (set (map :db/id backlinks)) (set (map :db/id (concat children pasted)))))))))

(deftest copy-paste-ref-tree-property
  (let [property (prop/for-all [formats (gen/vector (gen/elements ["" "**" "*" "~~" "=="]) 1 6)
                                page-title (gen/elements ["changelog" "Release notes" "更新日志" "C++"])]
                   (copy-ref-tree-preserved? formats page-title))
        result (tc/quick-check 60 property :seed 4217)]
    (is (:pass? result) (pr-str result))))
