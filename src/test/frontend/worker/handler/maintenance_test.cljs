(ns frontend.worker.handler.maintenance-test
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [frontend.worker.handler.maintenance :as maintenance]
            [frontend.worker.state :as worker-state]
            [logseq.common.util :as common-util]
            [logseq.db.frontend.schema :as db-schema]
            [logseq.db.sqlite.gc :as sqlite-gc]))

(defn- with-worker-graph
  [repo last-gc-at f]
  (let [conn (d/create-conn db-schema/schema)
        prev-sqlite @worker-state/*sqlite-conns
        prev-conn @worker-state/*datascript-conns]
    (when (some? last-gc-at)
      (d/transact! conn [{:db/ident :logseq.kv/graph-last-gc-at
                          :kv/value last-gc-at}]))
    (reset! worker-state/*sqlite-conns {repo {:db #js {:exec (fn [_])}}})
    (reset! worker-state/*datascript-conns {repo conn})
    (try
      (f conn)
      (finally
        (reset! worker-state/*sqlite-conns prev-sqlite)
        (reset! worker-state/*datascript-conns prev-conn)))))

(deftest maybe-gc-graph-skips-when-last-gc-is-recent
  (let [repo "gc-skip"
        recent (common-util/time-ms)
        calls (atom [])]
    (with-worker-graph
      repo recent
      (fn [conn]
        (with-redefs [maintenance/gc-graph! (fn [& args]
                                              (swap! calls conj args)
                                              {:total 1 :deleted 0})]
          (is (nil? (maintenance/maybe-gc-graph! repo {:vacuum? :never})))
          (is (empty? @calls))
          (is (= recent (:kv/value (d/entity @conn :logseq.kv/graph-last-gc-at)))))))))

(deftest maybe-gc-graph-runs-when-last-gc-is-stale
  (let [repo "gc-stale"
        calls (atom [])]
    (with-worker-graph
      repo 0
      (fn [_conn]
        (with-redefs [maintenance/gc-graph! (fn [& args]
                                              (swap! calls conj args)
                                              {:total 10 :deleted 4})]
          (is (= {:total 10 :deleted 4}
                 (maintenance/maybe-gc-graph! repo {:vacuum? :never})))
          (is (= [[repo {:vacuum? :never}]] @calls)))))))

(deftest maybe-gc-graph-runs-when-last-gc-is-missing
  (testing "Graphs that have never been collected are due immediately"
    (let [repo "gc-missing"
          calls (atom [])]
      (with-worker-graph
        repo nil
        (fn [_conn]
          (with-redefs [maintenance/gc-graph! (fn [graph opts]
                                                (swap! calls conj [graph opts])
                                                {:total 0 :deleted 0})]
            (maintenance/maybe-gc-graph! repo {:vacuum? :when-needed})
            (is (= [[repo {:vacuum? :when-needed}]] @calls))
            (is (true? (sqlite-gc/due-for-gc? nil)))))))))
