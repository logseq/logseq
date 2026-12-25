(ns frontend.worker.react-bench
  "Speed benchmark for affected query keys on a bulk insert, moved out of
  frontend.worker.react-test, which proves its sibling lookups instead. Run by
  `bb dev:benchmark`, never by the unit tests."
  (:require [cljs.test :refer [deftest is]]
            [datascript.core :as d]
            [frontend.bench-util :as bench]
            [frontend.worker.react :as worker-react]
            [logseq.db.test.helper :as db-test]))

(deftest ^:benchmark affected-keys-bulk-insert-does-not-recompute-right-siblings-per-block
  (let [block-count 300
        conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Bulk insert"}}])
        page (db-test/find-page-by-title @conn "Bulk insert")
        tx-report (d/transact! conn
                               (mapv (fn [idx]
                                       {:block/uuid (random-uuid)
                                        :block/title (str "Inserted " idx)
                                        :block/page (:db/id page)
                                        :block/parent (:db/id page)
                                        :block/order (str "a" idx)
                                        :block/created-at 1
                                        :block/updated-at 1})
                                     (range block-count)))
        {:keys [elapsed result]} (bench/time-ms #(doall (worker-react/get-affected-queries-keys tx-report)))]
    (is (<= block-count
            (count (filter (fn [[k]]
                             (= :frontend.worker.react/block k))
                           result))))
    (bench/report! "affected query keys, 300 inserted siblings" elapsed 1000 "ms")))
