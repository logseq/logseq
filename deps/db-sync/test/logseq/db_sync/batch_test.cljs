(ns logseq.db-sync.batch-test
  (:require [logseq.test-text :refer [sample]]
            [cljs.test :refer [deftest is testing]]
            [logseq.db-sync.batch :as batch]))

(deftest rows->insert-batches-test
  (testing "splits rows into batches based on max params"
    (let [rows [[1 (sample "a") nil]
                [2 (sample "b") nil]
                [3 (sample "c") nil]]
          batches (batch/rows->insert-batches "kvs_import" rows {:max-params 6})]
      (is (= 2 (count batches)))
      (is (= [1 (sample "a") nil 2 (sample "b") nil] (:args (first batches))))
      (is (= [3 (sample "c") nil] (:args (second batches))))
      (is (string? (:sql (first batches))))
      (is (string? (:sql (second batches))))))
  (testing "empty rows returns no batches"
    (is (= [] (batch/rows->insert-batches "kvs_import" [] {:max-params 6})))))
