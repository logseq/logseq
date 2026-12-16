(ns frontend.components.select-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.components.select :as select]))

(deftest item-renderer-icon-test
  (let [{:keys [icon-fn icon-variant-fn]} (#'select/create-item-renderer-config false (atom #{}) identity)]
    (testing "a new option gets the plus on the blue create tile"
      (is (= "plus" (icon-fn {:label "New option: \"Person\""})))
      (is (= :create (icon-variant-fn {:label "New option: \"Person\""}))))
    (testing "other items get the property icon on the default tile"
      (is (= "property" (icon-fn {:label "Company"})))
      (is (= :default (icon-variant-fn {:label "Company"})))
      (is (= :default (icon-variant-fn {:label [:span "Company"]}))))
    (testing "an item can bring its own icon and variant"
      (is (= "hash" (icon-fn {:label "Person" :icon "hash"})))
      (is (= :raw (icon-variant-fn {:label "Person" :icon-variant :raw}))))
    (testing "an item showing its icon in its label has none of its own"
      (is (nil? (icon-fn {:label [:span "Company"] :icon false}))))))
