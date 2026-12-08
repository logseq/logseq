(ns frontend.components.block-test
  (:require [cljs.test :refer [deftest is testing]]
            [clojure.string :as string]
            [frontend.components.block :as block]
            [frontend.format.mldoc :as mldoc]
            [logseq.graph-parser.mldoc :as gp-mldoc]))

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

(deftest colored-highlight-map-inline-test
  (testing "[[#blue]]==text== renders as a colored mark, not a page-ref"
    (let [ast (gp-mldoc/inline->edn "[[#blue]]==hi=="
                                    (mldoc/get-default-config :markdown))
          hiccup (block/map-inline {} ast)
          mark (first hiccup)]
      (is (= 1 (count hiccup)))
      (is (= :mark (first mark)))
      (is (= "blue" (:data-hl-color (second mark))))
      (is (string/includes? (str (get-in mark [1 :style :background-color])) "blue"))))

  (testing "plain ==text== stays an uncolored highlight"
    (let [ast (gp-mldoc/inline->edn "==hi=="
                                    (mldoc/get-default-config :markdown))
          hiccup (block/map-inline {} ast)
          mark (first hiccup)]
      (is (= :mark (first mark)))
      (is (nil? (:data-hl-color (second mark))))))

  (testing "plain text stays a seq of strings so HSX does not treat it as a tag"
    (let [ast (gp-mldoc/inline->edn "pending"
                                    (mldoc/get-default-config :markdown))
          hiccup (block/map-inline {} ast)]
      (is (seq? hiccup))
      (is (not (vector? hiccup)))
      (is (= "pending" (first hiccup))))))
