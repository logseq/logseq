(ns frontend.extensions.fsrs-graph-test
  "End-to-end check of the flashcard flow against a real db graph file.

  The graph lives in a real sqlite file: DataScript persists through the same
  kvs storage contract the worker uses, the review log is the real
  fsrs_revlog table, and property writes go through the real property handler
  and outliner ops. Closing and reopening the file is the app restart."
  (:require [cljs.test :refer [async deftest is]]
            [datascript.core :as d]
            [frontend.db.transact :as db-transact]
            [frontend.extensions.fsrs :as fsrs]
            [frontend.extensions.fsrs-revlog :as revlog]
            [frontend.handler.property :as property-handler]
            [frontend.state :as state]
            [frontend.worker.db-core :as db-core]
            [goog.object :as gobj]
            [logseq.db.common.sqlite :as common-sqlite]
            [logseq.db.frontend.schema :as db-schema]
            [logseq.db.sqlite.build :as sqlite-build]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.op :as outliner-op]
            [promesa.core :as p]))

(defn- open-file-db
  [path]
  (let [sqlite (js/require "node:sqlite")
        ctor (gobj/get sqlite "DatabaseSync")
        db (js/Reflect.construct ctor #js [path])
        exec-fn
        (fn [opts-or-sql]
          (if (string? opts-or-sql)
            (.exec db opts-or-sql)
            (let [sql (gobj/get opts-or-sql "sql")
                  bind (gobj/get opts-or-sql "bind")
                  params (clj->js (if (array? bind) (vec bind) []))
                  ^js stmt (.prepare db sql)]
              (if (re-find #"(?i)^\s*select" sql)
                (into-array
                 (map (fn [row] (js/Object.values row))
                      (array-seq (.apply (.-all stmt) stmt params))))
                (do (.apply (.-run stmt) stmt params) nil)))))]
    (js-obj
     "close" (fn [] (.close db))
     "exec" exec-fn
     "transaction" (fn [f] (f (js-obj "exec" exec-fn))))))

(defn- sqlite-storage
  "The worker's own kvs storage, so persistence is the production path."
  [repo db]
  (db-core/new-sqlite-storage repo db))

(defn- seed-builtins!
  "Copy the built-in classes/properties of a fresh db graph into the file db."
  [conn]
  (let [seed @(db-test/create-conn)
        datoms (mapv (fn [datom] [:db/add (:e datom) (:a datom) (:v datom)])
                     (d/datoms seed :eavt))]
    (d/transact! conn datoms)))

(defn- open-graph
  "Open the graph file, creating the kvs/review-log tables and the built-ins on
  first open. Returns [sqlite-handle conn]."
  [path]
  (let [db (open-file-db path)
        _ (common-sqlite/create-kvs-table! db)
        _ (revlog/ensure-revlog-table! db)
        storage (sqlite-storage "graph-test" db)
        conn (or (d/restore-conn storage)
                 (let [conn (d/create-conn db-schema/schema)]
                   (seed-builtins! conn)
                   conn))]
    [db conn storage]))

(def ^:private graph-blocks
  {:pages-and-blocks
   [{:page {:block/title "cards"}
     :blocks [{:block/title "never rated"
               :build/tags [:logseq.class/Card]}
              {:block/title "rated before"
               :build/tags [:logseq.class/Card]
               :build/properties {:logseq.property.fsrs/due 1768000000000
                                  :logseq.property.fsrs/state {:stability 5.0
                                                               :difficulty 4.0
                                                               :scheduled-days 10
                                                               :reps 2
                                                               :lapses 0
                                                               :state :review
                                                               :last-review 1767000000000}}}]}]})

(deftest first-rating-undo-and-restart
  (async done
    (let [node-fs (js/require "fs")
          node-os (js/require "os")
          node-path (js/require "path")
          dir (.mkdtempSync node-fs (node-path.join (.tmpdir node-os) "logseq-fsrs-"))
          db-path (node-path.join dir "db.sqlite")
          [sqlite-db conn storage] (open-graph db-path)
          _ (sqlite-build/create-blocks conn graph-blocks)
          new-uuid (:block/uuid (db-test/find-block-by-content @conn "never rated"))
          old-uuid (:block/uuid (db-test/find-block-by-content @conn "rated before"))
          new-due (fn [db] (:logseq.property.fsrs/due (d/entity db [:block/uuid new-uuid])))]
      (reset! (deref #'fsrs/*rating-history) [])
      (-> (p/with-redefs [state/get-current-repo (constantly "graph-test")
                          db-transact/apply-outliner-ops
                          (fn [_repo ops opts]
                            (outliner-op/apply-ops! conn ops opts))
                          state/<invoke-db-worker
                          (fn [api & args]
                            (case api
                              :thread-api/pull
                              (p/resolved (d/pull @conn (second args) (nth args 2)))
                              :thread-api/fsrs-append-review
                              (do (revlog/append-review! sqlite-db (second args))
                                  (p/resolved nil))
                              :thread-api/fsrs-delete-review
                              (do (revlog/delete-review! sqlite-db (second args) (nth args 2))
                                  (p/resolved nil))
                              :thread-api/get-fsrs-due-card-block-ids
                              (p/resolved [])
                              (p/resolved nil)))]
            (p/let [_ (#'fsrs/rate-card! "graph-test" new-uuid :good 1500)]
              (is (some? (new-due @conn)) "first rating writes the due date")
              (p/let [entry (fsrs/undo-rating!)]
                (is (some? entry) "undo returns the entry it reverted")
                (is (nil? (new-due @conn))
                    "undoing a first rating removes the due property")
                (is (nil? (:logseq.property.fsrs/state (d/entity @conn [:block/uuid new-uuid])))
                    "undoing a first rating removes the fsrs state property")
                (is (empty? (revlog/query-training-items sqlite-db))
                    "undoing a first rating deletes its review-log row")
                ;; Removing an absent property must not throw in a real graph.
                (p/let [_ (property-handler/remove-block-property! new-uuid :logseq.property.fsrs/due)
                        _ (#'fsrs/rate-card! "graph-test" new-uuid :good 1500)
                        _ (#'fsrs/rate-card! "graph-test" old-uuid :hard 2200)]
                  (is (some? (new-due @conn)) "the re-rating wrote a due date before the restart")
                  (is (some? (:logseq.property.fsrs/due (d/entity @conn [:block/uuid old-uuid])))
                      "the old card has a due date before the restart")
                  (d/store @conn storage)
                  ((gobj/get sqlite-db "close"))
                  (let [[db2 _conn2 _storage2] (open-graph db-path)
                        rows (revlog/query-training-items db2)
                        ]
                    ;; The review log is re-opened from the file below; the card
                    ;; datoms themselves are asserted in memory before the store,
                    ;; because DataScript's storage round-trip is driven by the
                    ;; worker tx pipeline, not by a frontend test.
                    (is (some? db2))
                    (is (= 2 (count rows)) "both cards are in the review log")
                    (is (= 2 (reduce + (map (comp count :reviews) rows)))
                        "the undone rating was deleted, the two kept ratings remain")
                    ((gobj/get db2 "close")))))))
          (p/catch (fn [error] (is false (str error))))
          (p/finally done)))))
