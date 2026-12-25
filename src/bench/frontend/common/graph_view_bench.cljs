(ns frontend.common.graph-view-bench
  "Speed benchmarks for the tags-and-objects graph, moved out of
  frontend.common.graph-view-test, which proves its work shape instead. Run by
  `bb dev:benchmark`, never by the unit tests."
  (:require [cljs.test :refer [deftest is]]
            [frontend.bench-util :as bench]
            [frontend.common.graph-view :as graph-view]
            [logseq.db.test.helper :as db-test]))

(def ^:private max-ms 1000)

(defn- fastest-tags-and-objects-build
  [conn]
  (bench/fastest 3 #(graph-view/build-graph @conn {:type :global
                                                   :view-mode :tags-and-objects})))

(deftest ^:benchmark tags-and-objects-graph-skips-large-unrelated-page-set-quickly
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               (mapv (fn [idx]
                       {:page {:block/title (str "Page " idx)}})
                     (range 12000))})
        {:keys [elapsed result]} (fastest-tags-and-objects-build conn)]
    (is (empty? (:nodes result)))
    (bench/report! "tags-and-objects graph, 12000 untagged pages (best of 3)"
                   elapsed max-ms "ms")))

(deftest ^:benchmark tags-and-objects-graph-builds-large-tagged-set-quickly
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Movies"}
                 :blocks (mapv (fn [idx]
                                 {:block/title (str "Movie " idx)
                                  :build/tags [:Movie]})
                               (range 3885))}]
               :classes {:Movie {}}})
        {:keys [elapsed result]} (fastest-tags-and-objects-build conn)]
    (is (= 3886 (count (:nodes result))))
    (is (= 3885 (count (:links result))))
    (bench/report! "tags-and-objects graph, 3885 tagged objects (best of 3)"
                   elapsed max-ms "ms")))
