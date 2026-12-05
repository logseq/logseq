(ns frontend.extensions.fsrs-revlog
  "FSRS review log kept in a dedicated SQLite table next to the graph db.

  Review history is append-only bookkeeping for parameter training and
  analytics: it is never referenced from blocks, never enters the DataScript
  graph and never lands on the undo stack. Every function takes the graph's
  sqlite handle (owned by the db worker) and goes through the repo-wide
  `.exec` contract: a plain SQL string, or an options object with
  :sql/:bind/:rowMode."
  (:require [clojure.string :as string]))

(def ^:private create-table-sql
  "CREATE TABLE IF NOT EXISTS fsrs_revlog (
     id             INTEGER PRIMARY KEY AUTOINCREMENT,
     card_uuid      TEXT    NOT NULL,
     review_time    INTEGER NOT NULL,
     rating         INTEGER NOT NULL,
     state_before   INTEGER NOT NULL,
     state_after    INTEGER NOT NULL,
     elapsed_days   REAL    NOT NULL DEFAULT 0,
     scheduled_days REAL    NOT NULL DEFAULT 0,
     duration_ms    INTEGER,
     tz_offset_min  INTEGER,
     memory_json    TEXT
   )")

(def ^:private create-index-sql
  "CREATE INDEX IF NOT EXISTS idx_fsrs_revlog_card_time
     ON fsrs_revlog (card_uuid, review_time ASC)")

(def ^:private insert-sql
  "INSERT INTO fsrs_revlog
     (card_uuid, review_time, rating, state_before, state_after,
      elapsed_days, scheduled_days, duration_ms, tz_offset_min, memory_json)
   VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)")

(def ^:private delete-sql
  "DELETE FROM fsrs_revlog WHERE card_uuid = ? AND review_time = ?")

(def ^:private select-training-sql
  "SELECT card_uuid, review_time, rating
     FROM fsrs_revlog
    ORDER BY card_uuid ASC, review_time ASC")

(def ^:private select-export-sql
  "SELECT card_uuid, review_time, rating, state_after, duration_ms
     FROM fsrs_revlog
    ORDER BY card_uuid ASC, review_time ASC")

(def csv-header "card_id,review_time,review_rating,review_state,review_duration")

(defn- exec!
  "Run a write statement with bound parameters."
  [db sql params]
  (.exec db #js {:sql sql :bind (clj->js (vec params))}))

(defn- exec-rows
  "Run a read statement with bound parameters, returning rows as vectors in
  column order."
  [db sql params]
  (js->clj (.exec db #js {:sql sql
                          :bind (clj->js (vec params))
                          :rowMode "array"})))

(defn ensure-revlog-table!
  "Create the review log table and its index if they do not exist yet."
  [db]
  (.exec db create-table-sql)
  (.exec db create-index-sql)
  nil)

(defn append-review!
  "Append one review. `review` carries
  :card-uuid :review-time :rating :state-before :state-after :elapsed-days
  :scheduled-days and optionally :duration-ms :tz-offset-min :memory."
  [db review]
  (exec! db insert-sql
         [(:card-uuid review)
          (:review-time review)
          (:rating review)
          (:state-before review)
          (:state-after review)
          (double (or (:elapsed-days review) 0))
          (double (or (:scheduled-days review) 0))
          (:duration-ms review)
          (:tz-offset-min review)
          (when-let [memory (:memory review)]
            (js/JSON.stringify (clj->js memory)))])
  nil)

(defn delete-review!
  "Remove the review of `card-uuid` recorded at `review-time` (epoch millis).
  Used when a rating has to be rolled back."
  [db card-uuid review-time]
  (exec! db delete-sql [card-uuid review-time])
  nil)

(defn- rows->training-items
  "Group [card-uuid review-time rating] rows into FSRS training items, ordered
  by review time, with `deltaT` as the fractional days since the previous
  review (0 for the first one)."
  [rows]
  (->> rows
       (partition-by first)
       (mapv (fn [card-rows]
               {:card-id (first (first card-rows))
                :reviews (mapv (fn [[_ review-time rating] previous-time]
                                 {:rating rating
                                  :delta-t (if previous-time
                                             (/ (- review-time previous-time) 86400000)
                                             0)})
                               card-rows
                               (cons nil (map second card-rows)))}))))

(defn query-training-items
  "Review history grouped per card, ready to be trained on."
  [db]
  (->> (exec-rows db select-training-sql [])
       (rows->training-items)))

(defn training-items->js
  "Convert `query-training-items` output into the shape
  `computeParameters` expects: [{:reviews [{:rating 3 :deltaT 0.0} ...]}]."
  [items]
  (clj->js (mapv (fn [{:keys [reviews]}]
                   {:reviews (mapv (fn [{:keys [rating delta-t]}]
                                     {:rating rating :deltaT delta-t})
                                   reviews)})
                 items)))

(defn- csv-cell
  [value]
  (cond
    (nil? value) ""
    (string? value) (if (re-find #"[,\"\n]" value)
                      (str "\"" (string/replace value "\"" "\"\"") "\"")
                      value)
    :else (str value)))

(defn- rows->csv
  [rows]
  (->> rows
       (map (fn [[card-id review-time rating state duration]]
              (string/join "," (map csv-cell [card-id review-time rating state duration]))))
       (cons csv-header)
       (string/join "\n")))

(defn export-csv
  "CSV export compatible with fsrs-optimizer / @open-spaced-repetition/binding
  (header: card_id,review_time,review_rating,review_state,review_duration)."
  [db]
  (-> (exec-rows db select-export-sql [])
      (rows->csv)))
