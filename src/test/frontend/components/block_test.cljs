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

(deftest anchor-link-label-test
  (testing "anchor links render their label, not the empty fragment"
    ;; Regression: "[1:30](#)" fell through to the anchor branch which
    ;; rendered (subs s 1), an empty string, hiding the label.
    (is (= '("1:30") (#'block/anchor-link-label {} [["Plain" "1:30"]] "#"))))

  (testing "unlabeled anchors fall back to the raw fragment"
    (is (= "foo" (#'block/anchor-link-label {} [] "#foo")))
    (is (= "foo" (#'block/anchor-link-label {} nil "#foo")))))
