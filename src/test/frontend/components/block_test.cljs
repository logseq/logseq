(ns frontend.components.block-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.components.block :as block]))

(deftest hashtag-search-tag-page-name-test
  (testing "tag-search links resolve to their page name"
    (is (= "tag" (#'block/hashtag-search-tag-page-name "#tag")))
    (is (= "foo" (#'block/hashtag-search-tag-page-name "#[[foo]]"))))

  (testing "blank lookups never reach page-reference"
    ;; Regression: "[x](#)" and "#[[ ]]" produced "", a truthy page-identity
    ;; lookup that the worker rejects, crashing the render.
    (is (nil? (#'block/hashtag-search-tag-page-name "#")))
    (is (nil? (#'block/hashtag-search-tag-page-name "#[[ ]]")))
    (is (nil? (#'block/hashtag-search-tag-page-name "")))))
