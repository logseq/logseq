(ns frontend.worker.handler.maintenance
  "Database schema, reset, and garbage-collection operations."
  (:require
   [datascript.core :as d]
   [frontend.common.thread-api :refer [def-thread-api]]
   [frontend.worker.state :as worker-state]
   [lambdaisland.glogi :as log]
   [logseq.common.util :as common-util]
   [logseq.db :as ldb]
   [logseq.db.sqlite.gc :as sqlite-gc]
   [me.tonsky.persistent-sorted-set :refer [BTSet]]))

(defonce ^:private *gc-running (atom #{}))

(defn- reset-db!
  [repo db-transit-str]
  (when-let [conn (get @worker-state/*datascript-conns repo)]
    (let [new-db (ldb/read-transit-str db-transit-str)
          new-db' (update new-db :eavt (fn [^BTSet eavt]
                                         (set! (.-storage eavt) (.-storage (:eavt @conn)))
                                         eavt))]
      (d/reset-conn! conn new-db' {:reset-conn! true})
      (d/reset-schema! conn (:schema new-db)))))

(def-thread-api :thread-api/reset-db
  [repo db-transit]
  (reset-db! repo db-transit)
  nil)

(defn- mark-last-gc-at!
  [conn]
  (ldb/transact! conn [{:db/ident :logseq.kv/graph-last-gc-at
                        :kv/value (common-util/time-ms)}]
                 {:skip-validate-db? true
                  :persist-op? false}))

(defn- checkpoint-after-gc!
  [db]
  (when (and db (fn? (.-exec db)))
    (try
      (.exec db "PRAGMA wal_checkpoint(TRUNCATE)")
      (catch :default _))))

(defn- maybe-vacuum!
  [db vacuum? stats]
  (when (and db
             (fn? (.-exec db))
             (case vacuum?
               :always true
               :never false
               (sqlite-gc/should-vacuum? stats)))
    (.exec db "VACUUM")))

(defn gc-graph!
  "Collect unreachable kvs nodes for an open graph.

  Callers must flush the live Datascript tree (`d/store`) first. Auto GC runs
  only on graph open, before listeners, because live Datascript snapshots can
  still reload replaced B-tree nodes from disk. Undo stores inverse ops, not
  old BTSet disk addresses.

  `vacuum?` is `:always` (manual) or `:when-needed` (open)."
  [repo {:keys [vacuum?] :or {vacuum? :always}}]
  (when-not (contains? @*gc-running repo)
    (swap! *gc-running conj repo)
    (try
      (let [{:keys [db]} (get @worker-state/*sqlite-conns repo)
            conn (get @worker-state/*datascript-conns repo)]
        (when (and db conn)
          (log/info :gc-sqlite-dbs {:repo repo :vacuum vacuum?})
          (d/store @conn)
          (let [stats (sqlite-gc/gc-kvs-table! db)]
            (maybe-vacuum! db vacuum? stats)
            (checkpoint-after-gc! db)
            (mark-last-gc-at! conn)
            (log/info :gc-sqlite-dbs-done stats)
            stats)))
      (finally
        (swap! *gc-running disj repo)))))

(defn maybe-gc-graph!
  "Run KVS GC when `:logseq.kv/graph-last-gc-at` is missing or stale."
  [repo opts]
  (when-let [conn (get @worker-state/*datascript-conns repo)]
    (let [last-gc-at (:kv/value (d/entity @conn :logseq.kv/graph-last-gc-at))]
      (when (sqlite-gc/due-for-gc? last-gc-at)
        (gc-graph! repo opts)))))

(def-thread-api :thread-api/gc-graph
  [repo]
  (gc-graph! repo {:vacuum? :always})
  nil)
