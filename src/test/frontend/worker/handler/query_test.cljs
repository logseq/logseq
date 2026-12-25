(ns frontend.worker.handler.query-test
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [frontend.worker.handler.query :as query-handler]
            [logseq.db.test.helper :as db-test]))

(defn- history-tx
  [block-id rows]
  (mapv (fn [{:keys [at status]}]
          {:block/uuid (random-uuid)
           :block/created-at at
           :logseq.property.history/block block-id
           :logseq.property.history/property :logseq.property/status
           :logseq.property.history/ref-value status})
        rows))

(defn- task-conn
  [{:keys [title repeated?]}]
  (db-test/create-conn-with-blocks
   {:pages-and-blocks
    [{:page {:block/title "Inbox"}
      :blocks [(cond-> {:block/title title
                        :build/tags [:logseq.class/Task]
                        :build/properties
                        {:logseq.property/status :logseq.property/status.todo}}
                 repeated?
                 (assoc-in [:build/properties :logseq.property.repeat/repeated?] true))]}]}))

(defn- spent-time
  [conn block-id now-ms]
  (query-handler/task-spent-time @conn block-id now-ms))

(defn- spent-seconds
  [conn block-id now-ms]
  (second (spent-time conn block-id now-ms)))

(deftest task-spent-time-non-repeat-sums-countable-intervals-test
  (testing "Todo→Done is counted"
    (let [conn (task-conn {:title "plain task"})
          block (db-test/find-block-by-content @conn "plain task")]
      (d/transact! conn (history-tx (:db/id block)
                                    [{:at 1000 :status :logseq.property/status.todo}
                                     {:at 4000 :status :logseq.property/status.done}]))
      (is (= 3 (spent-seconds conn (:db/id block) 10000)))))

  (testing "Doing intervals are summed and Todo idle before Doing is not"
    (let [conn (task-conn {:title "doing task"})
          block (db-test/find-block-by-content @conn "doing task")]
      (d/transact! conn (history-tx (:db/id block)
                                    [{:at 0 :status :logseq.property/status.todo}
                                     {:at 1000 :status :logseq.property/status.doing}
                                     {:at 3000 :status :logseq.property/status.done}
                                     {:at 4000 :status :logseq.property/status.doing}
                                     {:at 7000 :status :logseq.property/status.done}]))
      (is (= 5 (spent-seconds conn (:db/id block) 10000))
          "Doing→Done 2s + Doing→Done 3s; Todo→Doing is excluded")))

  (testing "Reopened non-repeat Todo→Done cycles are summed, not replaced"
    (let [conn (task-conn {:title "reopened task"})
          block (db-test/find-block-by-content @conn "reopened task")]
      (d/transact! conn (history-tx (:db/id block)
                                    [{:at 0 :status :logseq.property/status.todo}
                                     {:at 2000 :status :logseq.property/status.done}
                                     {:at 3000 :status :logseq.property/status.todo}
                                     {:at 8000 :status :logseq.property/status.done}]))
      (is (= 7 (spent-seconds conn (:db/id block) 10000))
          "First 2s cycle plus second 5s cycle")))

  (testing "Live Doing uses time since the Doing row"
    (let [conn (task-conn {:title "live doing"})
          block (db-test/find-block-by-content @conn "live doing")]
      (d/transact! conn (history-tx (:db/id block)
                                    [{:at 0 :status :logseq.property/status.todo}
                                     {:at 1000 :status :logseq.property/status.doing}]))
      (is (= 9 (spent-seconds conn (:db/id block) 10000))))))

(deftest task-spent-time-repeat-uses-latest-cycle-test
  (testing "db-test#1572: consecutive Dones without auto-reset Todo rows"
    (let [conn (task-conn {:title "repeat duration cycle test" :repeated? true})
          block (db-test/find-block-by-content @conn "repeat duration cycle test")]
      (d/transact! conn (history-tx (:db/id block)
                                    [{:at 0 :status :logseq.property/status.todo}
                                     {:at 2000 :status :logseq.property/status.done}
                                     {:at 20000 :status :logseq.property/status.done}
                                     {:at 23000 :status :logseq.property/status.done}]))
      (let [[history seconds] (spent-time conn (:db/id block) 30000)]
        (is (= 4 (count history))
            "Full status history is still returned for the UI")
        (is (= 3 seconds)
            "Latest Done→Done is 3s, not the first 2s cycle or the 23s sum")))

  (testing "Latest cycle is Todo→Done when auto-reset Todos were recorded"
    (let [conn (task-conn {:title "repeat with reset rows" :repeated? true})
          block (db-test/find-block-by-content @conn "repeat with reset rows")]
      (d/transact! conn (history-tx (:db/id block)
                                    [{:at 0 :status :logseq.property/status.todo}
                                     {:at 2000 :status :logseq.property/status.done}
                                     {:at 2100 :status :logseq.property/status.todo}
                                     {:at 20000 :status :logseq.property/status.done}
                                     {:at 20100 :status :logseq.property/status.todo}
                                     {:at 23100 :status :logseq.property/status.done}]))
      (is (= 3 (spent-seconds conn (:db/id block) 30000))
          "Last Todo→Done is 3s, not the first cycle or the sum"))))

  (testing "A trailing auto-reset Todo still shows the last completed cycle"
    (let [conn (task-conn {:title "repeat after reset" :repeated? true})
          block (db-test/find-block-by-content @conn "repeat after reset")]
      (d/transact! conn (history-tx (:db/id block)
                                    [{:at 0 :status :logseq.property/status.todo}
                                     {:at 2000 :status :logseq.property/status.done}
                                     {:at 20000 :status :logseq.property/status.done}
                                     {:at 20001 :status :logseq.property/status.todo}]))
      (is (= 18 (spent-seconds conn (:db/id block) 30000)))))

  (testing "First completed cycle matches non-repeat Todo→Done"
    (let [conn (task-conn {:title "repeat first cycle" :repeated? true})
          block (db-test/find-block-by-content @conn "repeat first cycle")]
      (d/transact! conn (history-tx (:db/id block)
                                    [{:at 0 :status :logseq.property/status.todo}
                                     {:at 2000 :status :logseq.property/status.done}]))
      (is (= 2 (spent-seconds conn (:db/id block) 10000)))))

  (testing "Live Doing after a completed cycle uses the current Doing interval"
    (let [conn (task-conn {:title "repeat live doing" :repeated? true})
          block (db-test/find-block-by-content @conn "repeat live doing")]
      (d/transact! conn (history-tx (:db/id block)
                                    [{:at 0 :status :logseq.property/status.todo}
                                     {:at 2000 :status :logseq.property/status.done}
                                     {:at 20000 :status :logseq.property/status.done}
                                     {:at 21000 :status :logseq.property/status.doing}]))
      (is (= 4 (spent-seconds conn (:db/id block) 25000))
          "now - Doing, not the previous 18s cycle")))

  (testing "Abandoned Doing after one completion does not mix cycles"
    (let [conn (task-conn {:title "repeat paused second cycle" :repeated? true})
          block (db-test/find-block-by-content @conn "repeat paused second cycle")]
      (d/transact! conn (history-tx (:db/id block)
                                    [{:at 0 :status :logseq.property/status.todo}
                                     {:at 20000 :status :logseq.property/status.done}
                                     {:at 21000 :status :logseq.property/status.doing}
                                     {:at 26000 :status :logseq.property/status.todo}]))
      (is (= 20 (spent-seconds conn (:db/id block) 30000))
          "Todo→Done of the completed cycle, not completed work plus Doing→Todo"))))
