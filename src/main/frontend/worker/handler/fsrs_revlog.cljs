(ns frontend.worker.handler.fsrs-revlog
  "Thread APIs for the SQLite-backed FSRS review log.
  The review log is not part of the graph db: it is a plain table next to it,
  written by the db worker through the graph's sqlite handle."
  (:require [frontend.common.thread-api :refer [def-thread-api]]
            [frontend.extensions.fsrs-revlog :as fsrs-revlog]
            [frontend.worker.state :as worker-state]))

(defonce ^:private *ensured-repos (atom #{}))

(defn- revlog-db
  "The graph's sqlite handle, with the review log table created on first use
  for this repo."
  [repo]
  (when-let [db (worker-state/get-sqlite-conn repo :db)]
    (when-not (contains? @*ensured-repos repo)
      (fsrs-revlog/ensure-revlog-table! db)
      (swap! *ensured-repos conj repo))
    db))

(def-thread-api :thread-api/fsrs-append-review
  [repo review]
  (when-let [db (revlog-db repo)]
    (fsrs-revlog/append-review! db review)))

(def-thread-api :thread-api/fsrs-delete-review
  [repo card-uuid review-time]
  (when-let [db (revlog-db repo)]
    (fsrs-revlog/delete-review! db card-uuid review-time)))

(def-thread-api :thread-api/fsrs-query-training-items
  [repo]
  (when-let [db (revlog-db repo)]
    (fsrs-revlog/query-training-items db)))

(def-thread-api :thread-api/fsrs-export-csv
  [repo]
  (when-let [db (revlog-db repo)]
    (fsrs-revlog/export-csv db)))
