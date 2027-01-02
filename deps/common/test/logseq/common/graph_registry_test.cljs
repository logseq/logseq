(ns logseq.common.graph-registry-test
  (:require [logseq.test-text :refer [sample]]
            [cljs.test :refer [deftest is]]
            [logseq.common.graph-registry :as registry]))

(deftest registry-normalizes-graph-name-whitespace
  (let [entries (registry/upsert-entry [] {:graph-id "graph-id"
                                         :repo (str " logseq_db_" (sample "space name "))
                                         :graph-name (str " " (sample "space name "))})]
    (is (= (str "logseq_db_" (sample "space name")) (:repo (first entries))))
    (is (= (sample "space name") (:graph-name (first entries))))
    (doseq [identifier [(str " " (sample "space name ")) (str " logseq_db_" (sample "space name ")) (str "logseq_db_ " (sample "space name "))]]
      (is (= "graph-id" (:graph-id (registry/resolve-target entries {:graph-identifier identifier})))))))
