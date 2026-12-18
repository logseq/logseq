(ns frontend.components.combobox.item-renderer-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.components.combobox.item-renderer :as item-renderer]))

(defn- texts
  [hiccup]
  (filter string? (tree-seq #(and (coll? %) (not (map? %))) seq hiccup)))

(deftest new-item-row-quotes-test
  (let [config {:new-item-patterns ["New option:" "New tag:" "Convert"]}
        render #(#'item-renderer/render-content {:label %} false config)]
    (testing "a new option's text is in curly quotes"
      (is (= ["New option:" "“Person”"]
             (texts (render "New option: Person")))))
    (testing "so is a new tag's"
      (is (= ["New tag:" "“Person”"]
             (texts (render "New tag: Person")))))
    (testing "a locale's own colon is kept, not doubled"
      (let [render #(#'item-renderer/render-content {:label %} false {:new-item-patterns [%2]})]
        (is (= ["新标签：" "“Person”"] (texts (render "新标签： Person" "新标签："))))
        (is (= ["Nouvelle étiquette :" "“Person”"] (texts (render "Nouvelle étiquette : Person" "Nouvelle étiquette :"))))
        (is (= ["New tag:" "“Person”"] (texts (render "New tag Person" "New tag"))) "one added when it has none")))
    (testing "a convert row renders its translated sentence around the page name"
      (is (= ["Convert \"" "Person" "\" to property"]
             (texts (render "Convert \"Person\" to property")))))))
