(ns logseq.db-sync.node.rate-limit
  "In-memory token-bucket limiters for the Node db-sync adapter.

  Shape matches the Cloudflare Workers Rate Limiting binding used by
  `logseq.db-sync.worker.dispatch`: `.limit({key})` -> `{success: boolean}`."
  (:require [promesa.core :as p]))

;; Keep in sync with deps/db-sync/worker/wrangler.toml [[ratelimits]].simple
(def semantic-read-limit 120)
(def semantic-read-period-s 60)
(def semantic-write-limit 20)
(def semantic-write-period-s 60)

(def ^:private max-bucket-keys 4096)

(defn- now-ms []
  (.now js/Date))

(defn- evict-stale [buckets now evict-after]
  (if (<= (count buckets) max-bucket-keys)
    buckets
    (let [kept (into {}
                     (keep (fn [[k bucket]]
                             (when (< (- now (:updated-at bucket)) evict-after)
                               [k bucket])))
                     buckets)]
      (if (<= (count kept) max-bucket-keys)
        kept
        (->> kept
             (sort-by (comp :updated-at val))
             (take-last max-bucket-keys)
             (into {}))))))

(defn- take-token
  [{:keys [tokens updated-at]} limit period-ms now]
  (let [elapsed (max 0 (- now updated-at))
        refilled (min limit (+ tokens (/ (* elapsed limit) period-ms)))]
    (if (>= refilled 1)
      [{:tokens (dec refilled) :updated-at now} true]
      [{:tokens refilled :updated-at now} false])))

(defn- limit-fn [buckets limit period-ms evict-after clock]
  (fn [^js opts]
    (let [key (aget opts "key")
          now (clock)
          success? (volatile! false)]
      (swap! buckets
             (fn [m]
               (let [cleaned (evict-stale m now evict-after)
                     bucket (get cleaned key {:tokens limit :updated-at now})
                     pair (take-token bucket limit period-ms now)
                     next-bucket (first pair)
                     ok? (second pair)]
                 (vreset! success? ok?)
                 (assoc cleaned key next-bucket))))
      (p/resolved (js-obj "success" @success?)))))

(defn token-bucket-limiter
  "Return a limiter with `limit` tokens that refill fully every `period-s` seconds.

  Optional `clock` is a zero-arg function returning epoch milliseconds."
  ([limit period-s]
   (token-bucket-limiter limit period-s now-ms))
  ([limit period-s clock]
   (let [period-ms (* period-s 1000)
         evict-after (* 2 period-ms)
         buckets (atom {})]
     (js-obj "limit" (limit-fn buckets limit period-ms evict-after clock)))))
