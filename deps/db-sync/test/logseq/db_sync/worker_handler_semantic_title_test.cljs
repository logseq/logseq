(ns logseq.db-sync.worker-handler-semantic-title-test
  (:require [cljs.test :refer [deftest is]]
            [logseq.db-sync.worker.handler.semantic :as semantic]))

(deftest prepare-block-title-skips-page-refs-on-query-values-test
  (let [destructuring "(for [[t]] [:span t])"
        slash-title "(for [[a b] xs] [:span (/ a b)])]]"
        query-value {:logseq.property/created-from-property {:db/ident :logseq.property/query}}]
    (is (= {:block/title destructuring}
           (#'semantic/prepare-block-title! nil false destructuring query-value)))
    (is (= {:block/title slash-title}
           (#'semantic/prepare-block-title! nil false slash-title query-value))
        "Query value [[.../...]] must not be parsed as a page name")))
