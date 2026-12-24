(ns frontend.format.mldoc-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.format.mldoc :as mldoc]))

(deftest reference-label-test
  (testing "plain-text aliases stay strings"
    (is (= "plain label" (mldoc/reference-label [["Plain" "plain label"]])))
    (is (= "ab" (mldoc/reference-label [["Plain" "a"] ["Plain" "b"]])))
    (is (= "alias" (mldoc/reference-label "alias"))))

  (testing "empty labels are nil so page/block titles still show"
    (is (nil? (mldoc/reference-label nil)))
    (is (nil? (mldoc/reference-label "")))
    (is (nil? (mldoc/reference-label [])))
    (is (nil? (mldoc/reference-label [["Plain" ""]]))))

  (testing "math and other inlines keep their AST for map-inline"
    (let [display [["Latex_Fragment" ["Displayed" "a^2 + b^2 = c^2"]]]
          inline [["Latex_Fragment" ["Inline" "x^2"]]]
          mixed [["Plain" "see "] ["Latex_Fragment" ["Inline" "x^2"]]]]
      (is (= display (mldoc/reference-label display)))
      (is (= inline (mldoc/reference-label inline)))
      (is (= mixed (mldoc/reference-label mixed)))))

  (testing "plain->text still stringifies nested latex (do not use it as a ref label)"
    (is (= "[\"Displayed\" \"a^2 + b^2 = c^2\"]"
           (mldoc/plain->text [["Latex_Fragment" ["Displayed" "a^2 + b^2 = c^2"]]])))))
