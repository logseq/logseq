(ns frontend.db.query-dsl-bench
  "Speed benchmark for a multi-property dsl query, moved out of
  frontend.db.query-dsl-test, which proves the query's plan instead. Run by
  `bb dev:benchmark`, never by the unit tests."
  (:require [cljs.test :refer [deftest is use-fixtures]]
            [frontend.bench-util :as bench]
            [frontend.db.query-dsl :as query-dsl]
            [frontend.db.react :as react]
            [frontend.test.helper :as test-helper :include-macros true :refer [load-test-files]]
            [frontend.util :as util]))

(use-fixtures :each {:before test-helper/start-test-db!
                     :after test-helper/destroy-test-db!})

(def ^:private db-block-attrs
  ;; As frontend.db.query-dsl-test pulls blocks
  '[*
    {:block/page [:db/id :block/name :block/title :block/journal-day]}
    {:block/_parent ...}])

(defn- dsl-query
  [s]
  (react/clear-query-state!)
  (when-let [result (with-redefs [query-dsl/db-block-attrs db-block-attrs]
                      (query-dsl/query test-helper/test-db s))]
    (doall (map first (deref result)))))

(defn- fastest
  "The fastest of `attempts` calls of `f`, timed as the unit test did:
  `{:result value :time ms}`."
  [attempts f]
  (->> (repeatedly attempts #(util/with-time (f)))
       (apply min-key :time)))

(deftest ^:benchmark block-property-query-performance
  (let [pages (->> (repeat 10 {:tags ["tag1" "tag2"]})
                   (map-indexed (fn [idx {:keys [tags]}]
                                  {:page {:block/title (str "page" idx)
                                          :build/properties {:page-prop "b"}}
                                   :blocks [{:block/title (str "block for page" idx)
                                             :build/properties {:tagz (set (map #(vector :build/page {:block/title %}) tags))}}]}))
                   vec)
        _ (load-test-files pages)
        {:keys [result time]}
        (fastest 3 #(dsl-query "(and (property tagz tag1) (property tagz tag2))"))]
    (is (= 10 (count result)))
    ;; Specific number isn't as important as ensuring query doesn't take orders
    ;; of magnitude longer
    (bench/report! "dsl query, two properties over 10 pages (best of 3)" time 40 "ms")))
