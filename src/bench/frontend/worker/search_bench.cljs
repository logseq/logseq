(ns frontend.worker.search-bench
  "Speed benchmarks for search indexing and result combining, moved out of
  frontend.worker.search-test, which proves their work shape instead. Run by
  `bb dev:benchmark`, never by the unit tests."
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [frontend.bench-util :as bench]
            [frontend.worker.search :as search]
            [logseq.db :as ldb]
            [logseq.db.test.helper :as db-test]))

(def ^:private sync-search-indice-block-count 300)
(def ^:private sync-search-indice-max-ms 1000)

(defn- time-sync-search-indice-new-blocks
  [include-vector-title?]
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "Bulk Insert"}}]})
        page (db-test/find-page-by-title @conn "Bulk Insert")
        now 1760000000000
        tx-report (d/transact! conn
                               (mapv (fn [idx]
                                       {:block/uuid (random-uuid)
                                        :block/title (str "Inserted " idx)
                                        :block/page (:db/id page)
                                        :block/parent (:db/id page)
                                        :block/order (str "a" idx)
                                        :block/created-at now
                                        :block/updated-at now})
                                     (range sync-search-indice-block-count)))]
    (bench/time-ms #(:blocks-to-add
                     (search/sync-search-indice
                      tx-report
                      {:include-vector-title? include-vector-title?})))))

(deftest ^:benchmark sync-search-indice-300-new-blocks-performance-when-semantic-search-enabled
  (let [{:keys [elapsed result]} (time-sync-search-indice-new-blocks true)]
    (is (= sync-search-indice-block-count (count result)))
    (bench/report! "sync-search-indice, 300 new blocks, semantic search enabled"
                   elapsed sync-search-indice-max-ms "ms")))

(deftest ^:benchmark sync-search-indice-300-new-blocks-performance-when-semantic-search-disabled
  (let [{:keys [elapsed result]} (time-sync-search-indice-new-blocks false)]
    (is (= sync-search-indice-block-count (count result)))
    (bench/report! "sync-search-indice, 300 new blocks, semantic search disabled"
                   elapsed sync-search-indice-max-ms "ms")))

(defn- test-uuid-string
  [n]
  (let [hex (.toString n 16)]
    (str "00000000-0000-0000-0000-"
         (subs (str "000000000000" hex) (count hex)))))

(deftest ^:benchmark combine-results-large-result-benchmark
  (testing "combine-results' CPU time grows about linearly with the results"
    (let [ids (mapv test-uuid-string (range 1 2501))
          page-id (ids 42)
          keyword-results (map-indexed
                           (fn [idx id]
                             {:id id
                              :title (str "Result " idx)
                              :keyword-score (if (= id page-id) 0.5 1.0)})
                           ids)
          blocks (into {}
                       (map-indexed
                        (fn [idx id]
                          [id {:db/id idx
                               :block/uuid (uuid id)
                               :block/title (str "Result " idx)
                               :page? (= id page-id)}])
                        ids))]
      (with-redefs [d/entity (fn [_db [_attr id]]
                               (get blocks (str id)))
                    d/pull-many (fn [_db _selector lookup-refs]
                                  (mapv (fn [[_attr id]]
                                          (get blocks (str id)))
                                        lookup-refs))
                    ldb/hidden? (constantly false)
                    ldb/page? :page?]
        (let [combine (fn [results] #(doall (search/combine-results :db results)))
              ;; Ten times the results: linear work takes about ten times
              ;; as long (the sort a little more), a scan per result about
              ;; a hundred times. Timed together, so how loaded the machine
              ;; is moves both alike, not their ratio.
              small-ms (bench/median-cpu-ms (combine (take 250 keyword-results)))
              large-ms (bench/median-cpu-ms (combine keyword-results))]
          (println (str "BENCHMARK combine-results, median CPU time: 250 results " small-ms
                        " ms, 2500 results " large-ms " ms"))
          (bench/report! "combine-results, CPU time growth for 10x the results"
                         (/ large-ms small-ms) 25 "x"))))))
