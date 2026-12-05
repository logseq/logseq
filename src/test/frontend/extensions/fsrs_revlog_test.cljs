(ns frontend.extensions.fsrs-revlog-test
  "Exercises the review log against a real sqlite database. node:sqlite is used
  directly so the SQL (not just the string building) is verified; the adapter
  mirrors the repo-wide .exec contract the worker's handle implements."
  (:require [cljs.test :refer [async deftest is]]
            [clojure.string :as string]
            [frontend.extensions.fsrs :as fsrs]
            [frontend.extensions.fsrs-revlog :as revlog]
            [frontend.handler.property :as property-handler]
            [frontend.state :as state]
            [goog.object :as gobj]
            [promesa.core :as p]))

(defn- open-memory-db
  []
  (let [sqlite (js/require "node:sqlite")
        ctor (gobj/get sqlite "DatabaseSync")
        db (js/Reflect.construct ctor #js [":memory:"])]
    (js-obj
     "exec"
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
             (do (.apply (.-run stmt) stmt params)
                 nil))))))))

(defn- raw-rows
  [db sql]
  (js->clj (.exec db #js {:sql sql :rowMode "array"})))

(defn- ->review
  [card-uuid review-time rating]
  {:card-uuid card-uuid
   :review-time review-time
   :rating rating
   :state-before 2
   :state-after 2
   :elapsed-days 3.5
   :scheduled-days 10.25
   :duration-ms 4200
   :tz-offset-min 480
   :memory {:stability 10.5 :stabilityFast 9.5 :difficulty 4.25}})

(deftest ensure-revlog-table-is-idempotent
  (let [db (open-memory-db)]
    (revlog/ensure-revlog-table! db)
    (revlog/ensure-revlog-table! db)
    (is (= [["fsrs_revlog"]]
           (raw-rows db "select name from sqlite_master where type = 'table' and name = 'fsrs_revlog'")))
    (is (= [["idx_fsrs_revlog_card_time"]]
           (raw-rows db "select name from sqlite_master where type = 'index' and name = 'idx_fsrs_revlog_card_time'")))))

(deftest append-review-writes-every-field
  (let [db (open-memory-db)
        _ (revlog/ensure-revlog-table! db)]
    (revlog/append-review! db (->review "card-a" 1768000000000 3))
    (let [[row] (raw-rows db "select card_uuid, review_time, rating, state_before, state_after, elapsed_days, scheduled_days, duration_ms, tz_offset_min, memory_json from fsrs_revlog")]
      (is (= ["card-a" 1768000000000 3 2 2 3.5 10.25 4200 480
              "{\"stability\":10.5,\"stabilityFast\":9.5,\"difficulty\":4.25}"]
             row)))))

(deftest append-review-defaults-nullable-fields
  (let [db (open-memory-db)]
    (revlog/ensure-revlog-table! db)
    (revlog/append-review! db {:card-uuid "card-b" :review-time 1768000000000 :rating 1
                               :state-before 0 :state-after 1})
    (let [[row] (raw-rows db "select elapsed_days, scheduled_days, duration_ms, tz_offset_min, memory_json from fsrs_revlog")]
      (is (= [0.0 0.0 nil nil nil] row)))))

(deftest delete-review-removes-one-entry
  (let [db (open-memory-db)]
    (revlog/ensure-revlog-table! db)
    (revlog/append-review! db (->review "card-a" 1768000000000 3))
    (revlog/append-review! db (->review "card-a" 1768100000000 1))
    (revlog/delete-review! db "card-a" 1768000000000)
    (is (= [[1768100000000]]
           (raw-rows db "select review_time from fsrs_revlog order by review_time")))))

(deftest query-training-items-groups-and-orders-per-card
  (let [db (open-memory-db)
        day 86400000]
    (revlog/ensure-revlog-table! db)
    ;; Insert out of order across two cards to prove the query sorts.
    (revlog/append-review! db (->review "card-b" (+ 1000 (* 2 day)) 3))
    (revlog/append-review! db (->review "card-a" (+ 1000 (* 5 day)) 1))
    (revlog/append-review! db (->review "card-b" 1000 3))
    (revlog/append-review! db (->review "card-a" 1000 3))
    (let [items (revlog/query-training-items db)]
      (is (= ["card-a" "card-b"] (mapv :card-id items)))
      (is (= [{:rating 3 :delta-t 0}
              {:rating 1 :delta-t 5.0}]
             (:reviews (first items))))
      (is (= [{:rating 3 :delta-t 0}
              {:rating 3 :delta-t 2.0}]
             (:reviews (second items))))
      (is (= [{"reviews" [{"rating" 3 "deltaT" 0}
                          {"rating" 1 "deltaT" 5.0}]}]
             (-> (revlog/training-items->js [(first items)])
                 (js->clj)))))))

(deftest export-csv-has-header-and-quoted-cells
  (let [db (open-memory-db)]
    (revlog/ensure-revlog-table! db)
    (revlog/append-review! db (->review "card-a" 1768000000000 3))
    (revlog/append-review! db (assoc (->review "card,quoted" 1768100000000 4)
                                     :duration-ms nil))
    (let [lines (string/split-lines (revlog/export-csv db))]
      (is (= "card_id,review_time,review_rating,review_state,review_duration"
             (first lines)))
      ;; Rows sort by card_uuid, and "," sorts before "-".
      (is (= "\"card,quoted\",1768100000000,4,2," (nth lines 1))
          "card ids with commas stay quoted and a missing duration is empty")
      (is (= ["card-a" "1768000000000" "3" "2" "4200"]
             (string/split (nth lines 2) #","))))))

(defn- bridge-worker
  "Routes the fsrs thread APIs the frontend calls into this real sqlite db."
  [db block]
  (fn [api & args]
    (case api
      :thread-api/pull (p/resolved block)
      :thread-api/fsrs-append-review
      (do (revlog/append-review! db (second args)) (p/resolved nil))
      :thread-api/fsrs-delete-review
      (do (revlog/delete-review! db (second args) (nth args 2)) (p/resolved nil))
      :thread-api/get-fsrs-due-card-block-ids (p/resolved [])
      (p/resolved nil))))

(deftest undo-restores-card-state-and-deletes-the-log-row
  (async done
   (let [db (open-memory-db)
        block-uuid (random-uuid)
        block {:db/id 11
               :block/uuid block-uuid
               :block/tags [{:db/ident :logseq.class/Card}]
               :logseq.property.fsrs/due 1768000000000
               :logseq.property.fsrs/state {:stability 5.0
                                            :difficulty 4.0
                                            :scheduled-days 10
                                            :reps 2
                                            :lapses 0
                                            :state :review
                                            :last-review 1767000000000}}
        writes (atom [])]
    (revlog/ensure-revlog-table! db)
    (reset! (deref #'fsrs/*rating-history) [])
    (-> (p/with-redefs [state/get-current-repo (constantly "test-graph")
                        state/<invoke-db-worker (bridge-worker db block)
                        property-handler/set-block-properties!
                        (fn [_block-id properties]
                          (swap! writes conj properties)
                          (p/resolved nil))]
          (p/let [_ (#'fsrs/rate-card! "test-graph" 11 :good 1500)]
            (let [[[duration tz]] (raw-rows db "select duration_ms, tz_offset_min from fsrs_revlog")]
              (is (= 1500 duration))
              (is (some? tz))
              (is (= 1 (count (raw-rows db "select 1 from fsrs_revlog")))))
            (p/let [_ (fsrs/undo-rating!)]
              (is (empty? (raw-rows db "select 1 from fsrs_revlog"))
                  "Undo removes the row the rating appended")
              (is (= (:logseq.property.fsrs/state block)
                     (:logseq.property.fsrs/state (second @writes)))
                  "Undo restores the previous FSRS state")
              (is (= 1768000000000 (:logseq.property.fsrs/due (second @writes)))))))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done)))))
