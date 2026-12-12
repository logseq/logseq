(ns logseq.db-sync.test-sql
  (:require [clojure.string :as string]))

(defn- js-key [k]
  (cond
    (keyword? k) (string/replace (name k) "-" "_")
    (string? k) k
    :else (str k)))

(defn- js-row [m]
  (let [o (js-obj)]
    (doseq [[k v] m]
      (aset o (js-key k) v))
    o))

(defn- js-rows [rows]
  (into-array (map js-row rows)))

(defn make-sql []
  (let [state (atom {:tx-log {}
                     :meta {}
                     :kvs {}})]
    #js {:transaction (fn [f]
                        (let [before @state]
                          (try (f)
                               (catch :default error
                                 (reset! state before)
                                 (throw error)))))
         :exec (fn [sql & args]
                 (cond
                   (string/includes? sql "insert into kvs")
                   (let [[addr content addresses] args]
                     (swap! state assoc-in [:kvs addr] {:content content :addresses addresses})
                     nil)

                   (string/includes? sql "select content, addresses from kvs")
                   (if-let [row (get-in @state [:kvs (first args)])]
                     (js-rows [row])
                     (js-rows []))

                   (string/includes? sql "insert into tx_log")
                   (let [[t tx created-at outliner-op tx-id] args]
                     (swap! state update :tx-log assoc t {:t t
                                                          :tx tx
                                                          :created-at created-at
                                                          :outliner-op outliner-op
                                                          :tx-id tx-id})
                     nil)

                   (string/includes? sql "select t, tx, outliner_op, tx_id from tx_log")
                   (let [since (first args)
                         rows (->> (:tx-log @state)
                                   vals
                                   (filter (fn [row] (> (:t row) since)))
                                   (sort-by :t)
                                   (map (fn [row] {:t (:t row)
                                                   :tx (:tx row)
                                                   :tx-id (:tx-id row)
                                                   :outliner-op (:outliner-op row)})))]
                     (js-rows rows))

                   (string/includes? sql "delete from sync_meta")
                   (do
                     (swap! state assoc :meta {})
                     nil)

                   (string/includes? sql "insert into sync_meta")
                   (let [[k v] args]
                     (swap! state update :meta assoc k v)
                     nil)

                   (string/includes? sql "select value from sync_meta")
                   (let [k (first args)
                         value (get-in @state [:meta k])]
                     (if (some? value)
                       (js-rows [{:value value}])
                       (js-rows [])))

                   :else
                   nil))}))
