(ns logseq.db.sqlite.gc-test
  (:require ["fs" :as fs]
            ["path" :as node-path]
            [cljs.test :refer [deftest async use-fixtures is testing]]
            [datascript.core :as d]
            [logseq.db.common.sqlite-cli :as sqlite-cli]
            [logseq.db.sqlite.debug :as sqlite-debug]
            [logseq.db.sqlite.gc :as sqlite-gc]
            [logseq.db.sqlite.util :as sqlite-util]))

(use-fixtures
  :each
 ;; Cleaning tmp/ before leaves last tmp/ after a test run for dev and debugging
  {:before
   #(async done
           (if (fs/existsSync "tmp")
             (fs/rm "tmp" #js {:recursive true} (fn [err]
                                                  (when err (js/console.log err))
                                                  (done)))
             (done)))})

(defn- create-graph-dir
  [dir db-name]
  (fs/mkdirSync (node-path/join dir db-name) #js {:recursive true}))

(defn- kvs-count
  [^js sqlite]
  (.-c (.get (.prepare sqlite "select count(*) as c from kvs"))))

(defn- transact-and-retract-garbage!
  [conn n retract-n]
  (let [tx-data (mapv (fn [i] {:block/uuid (random-uuid)
                               :block/title (str "title " i)})
                      (range n))]
    (d/transact! conn tx-data)
    (d/transact! conn (mapv (fn [block]
                              [:db/retractEntity [:block/uuid (:block/uuid block)]])
                            (take retract-n tx-data)))))

(deftest due-for-gc-and-vacuum-helpers
  (testing "due-for-gc? treats missing and stale timestamps as due"
    (is (true? (sqlite-gc/due-for-gc? nil 1000)))
    (is (true? (sqlite-gc/due-for-gc? :missing 1000)))
    (is (true? (sqlite-gc/due-for-gc? 0 (+ sqlite-gc/gc-interval-ms 1))))
    (is (false? (sqlite-gc/due-for-gc? 100 (+ 100 (dec sqlite-gc/gc-interval-ms))))))
  (testing "VACUUM only when a meaningful fraction or count was freed"
    (is (false? (sqlite-gc/should-vacuum? {:total 100 :deleted 0})))
    (is (false? (sqlite-gc/should-vacuum? {:total 1000 :deleted 50})))
    (is (true? (sqlite-gc/should-vacuum? {:total 100 :deleted 20})))
    (is (true? (sqlite-gc/should-vacuum? {:total 200000 :deleted 10000})))))

(deftest gc-kvs-table-removes-unreachable-addrs
  (testing "Copy-on-write kvs nodes are collected in one reachability walk"
    (create-graph-dir "tmp/graphs" "gc-small")
    (let [{:keys [conn sqlite]} (sqlite-cli/open-sqlite-datascript! "tmp/graphs" "gc-small")]
      (transact-and-retract-garbage! conn 200 80)
      (let [before (kvs-count sqlite)
            unused-before (sqlite-gc/unused-addresses sqlite)
            stats (sqlite-gc/gc-kvs-table! sqlite)]
        (is (seq unused-before)
            "Retracts must leave unreachable kvs nodes")
        (is (= (count unused-before) (:deleted stats)))
        (is (= before (:total stats)))
        (is (< (kvs-count sqlite) before))
        (is (empty? (sqlite-gc/unused-addresses sqlite)))
        (is (empty? (sqlite-debug/find-missing-addresses-node-version sqlite)))
        (is (true? (sqlite-gc/ensure-no-garbage sqlite)))
        (is (seq (d/datoms @conn :eavt))
            "Live datoms remain queryable after GC")))))

(deftest gc-uses-exec-when-prepare-lacks-run
  (testing "sqlite-wasm has .prepare but not stmt.run; must not use better-sqlite3 APIs"
    (let [root (sqlite-util/write-transit-str {:eavt 2 :aevt 3 :avet 4})
          native-calls (atom [])
          exec-sqls (atom [])
          stmt (js-obj)
          db (js-obj)]
      (set! (.-finalize stmt) (fn [] (swap! native-calls conj :finalize)))
      (set! (.-prepare db) (fn [_]
                             (swap! native-calls conj :prepare)
                             stmt))
      (set! (.-exec db)
            (fn [opts]
              (let [sql (.-sql opts)]
                (swap! exec-sqls conj sql)
                (cond
                  (re-find #"addr = 0" sql) #js [#js [root]]
                  (re-find #"count\(\*\)" sql) #js [#js [5]]
                  (re-find #"select addr, addresses" sql)
                  #js [#js [0 nil] #js [1 nil] #js [2 nil] #js [3 nil] #js [4 nil]]
                  :else #js []))))
      (is (= {:total 5 :deleted 0} (sqlite-gc/gc-kvs-table! db)))
      (is (seq @exec-sqls) "WASM-style dbs must query via .exec")
      (is (not-any? #{:get :all :run} @native-calls)))))

(deftest gc-kvs-table-is-idempotent-when-clean
  (create-graph-dir "tmp/graphs" "gc-clean")
  (let [{:keys [conn sqlite]} (sqlite-cli/open-sqlite-datascript! "tmp/graphs" "gc-clean")]
    (d/transact! conn [{:block/uuid (random-uuid) :block/title "keep"}])
    (sqlite-gc/gc-kvs-table! sqlite)
    (let [after-first (kvs-count sqlite)
          stats (sqlite-gc/gc-kvs-table! sqlite)]
      (is (zero? (:deleted stats)))
      (is (= after-first (kvs-count sqlite)))
      (is (true? (sqlite-gc/ensure-no-garbage sqlite))))))

(deftest ^:long gc-kvs-table-test
  (testing "Create a datascript db, gc it and ensure there's no missing addrs and garbage addrs"
    (create-graph-dir "tmp/graphs" "test-db")

    (let [{:keys [conn sqlite]} (sqlite-cli/open-sqlite-datascript! "tmp/graphs" "test-db")
          tx-data (map (fn [i] {:block/uuid (random-uuid)
                                :block/title (str "title " i)})
                       (range 0 500000))]
      (println "DB start transacting")
      (d/transact! conn tx-data)
      (println "DB transacted")
      (let [non-ordered-tx (->> (shuffle tx-data)
                                (take 100000)
                                (map (fn [block] [:db/retractEntity [:block/uuid (:block/uuid block)]])))]
        (d/transact! conn non-ordered-tx))
      (println "gc time")
      (time (sqlite-gc/gc-kvs-table! sqlite))

      (is (empty? (sqlite-debug/find-missing-addresses-node-version sqlite))
          "Found missing addresses!")

      (is (true? (sqlite-gc/ensure-no-garbage sqlite))
          "Found garbage addresses!"))))
