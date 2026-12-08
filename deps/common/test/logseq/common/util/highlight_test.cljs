(ns logseq.common.util.highlight-test
  (:require [cljs.test :refer [deftest is testing]]
            [logseq.common.util.highlight :as highlight]))

(deftest color-name-test
  (testing "built-in highlight tokens"
    (is (= "blue" (highlight/color-name "#blue")))
    (is (= "blue" (highlight/color-name "[[#blue]]")))
    (is (= "blue" (highlight/color-name "HashTag-blue")))
    (is (= "yellow" (highlight/color-name "#Yellow"))))

  (testing "user page names with # are not highlight tokens"
    (is (nil? (highlight/color-name "foo#bar")))
    (is (nil? (highlight/color-name "#notacolor")))
    (is (nil? (highlight/color-name "blue")))))

(deftest split-colored-highlight-test
  (let [blue-link ["Link" {:url ["Page_ref" "#blue"]}]
        highlight ["Emphasis" [["Highlight"] [["Plain" "hi"]]]]
        other ["Plain" "x"]]
    (is (= {:color "blue" :content [["Plain" "hi"]] :remaining nil}
           (highlight/split-colored-highlight [blue-link highlight])))
    (is (= {:color "blue" :content nil :remaining (list other)}
           (highlight/split-colored-highlight [blue-link other])))
    (is (nil? (highlight/split-colored-highlight [other highlight])))))
