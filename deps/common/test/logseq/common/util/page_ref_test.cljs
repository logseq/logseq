(ns logseq.common.util.page-ref-test
  (:require [logseq.test-text :refer [sample]]
            [logseq.common.util.page-ref :as page-ref]
            [cljs.test :refer [are deftest]]))

(deftest page-ref?
  (are [x y] (= (page-ref/page-ref? x) y)
       "[[page]]" true
       (str "[[" (sample "another page]]")) true
       (str "[[" (sample "some [[nested]] page]]")) true
       (str "[" (sample "single bracket]")) false
       (sample "no brackets") false))
