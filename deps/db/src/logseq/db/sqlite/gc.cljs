(ns logseq.db.sqlite.gc
  "GC unused addresses from `kvs` table.
  Persistent-sorted-set flushes copy-on-write B-tree nodes and never deletes
  replaced ones. Reachability is walked once from the Datascript index roots in
  addr 0 (`:eavt`, `:aevt`, `:avet`) plus internal addrs `#{0 1}`."
  (:require [cljs-bean.core :as bean]
            [clojure.set :as set]
            [clojure.string :as string]
            [logseq.db.sqlite.util :as sqlite-util]))

(def gc-interval-ms
  "Auto KVS GC runs when last-gc-at is missing or older than this interval."
  (* 15 60 1000))

(def ^:private delete-batch-size 400)
(def ^:private vacuum-min-freed-count 10000)
(def ^:private vacuum-min-freed-fraction 0.10)

(defn due-for-gc?
  ([last-gc-at]
   (due-for-gc? last-gc-at (js/Date.now)))
  ([last-gc-at now]
   (or (not (number? last-gc-at))
       (> (- now last-gc-at) gc-interval-ms))))

(defn should-vacuum?
  [{:keys [total deleted]}]
  (let [total (or total 0)
        deleted (or deleted 0)]
    (and (pos? deleted)
         (or (>= deleted vacuum-min-freed-count)
             (and (pos? total)
                  (>= (/ deleted total) vacuum-min-freed-fraction))))))

(defn- native-sqlite?
  "better-sqlite3 statements have `.run`. sqlite-wasm also exposes `.prepare`,
  and the Node worker wrapper exposes only object-style `.exec`."
  [^js db]
  (boolean
   (and (fn? (.-prepare db))
        (try
          (let [^js stmt (.prepare db "select 1")]
            (try
              (fn? (.-run stmt))
              (finally
                (cond
                  (fn? (.-finalize stmt)) (.finalize stmt)
                  (fn? (.-free stmt)) (.free stmt)))))
          (catch :default _
            false)))))

(defn- parse-addresses
  [addresses]
  (cond
    (nil? addresses) nil
    (string? addresses) (bean/->clj (js/JSON.parse addresses))
    :else (bean/->clj addresses)))

(defn- read-addr-0-content
  [^js db]
  (if (native-sqlite? db)
    (let [^js stmt (.prepare db "select content from kvs where addr = ?")
          row (.get stmt 0)]
      (when row (.-content row)))
    (some->> (.exec db #js {:sql "select content from kvs where addr = 0"
                            :rowMode "array"})
             bean/->clj
             ffirst)))

(defn- read-root-schema
  [db]
  (let [content (read-addr-0-content db)]
    (when-not (string? content)
      (throw (ex-info "kvs addr 0 is missing; not a Datascript storage db"
                      {:type :db/kvs-gc-invalid})))
    (sqlite-util/read-transit-str content)))

(defn- kvs-count
  [^js db]
  (if (native-sqlite? db)
    (let [^js stmt (.prepare db "select count(*) as c from kvs")]
      (.-c (.get stmt)))
    (or (some->> (.exec db #js {:sql "select count(*) from kvs"
                                :rowMode "array"})
                 bean/->clj
                 ffirst)
        0)))

(defn- kvs-rows
  [^js db]
  (if (native-sqlite? db)
    (let [^js stmt (.prepare db "select addr, addresses from kvs")]
      (bean/->clj (.all stmt)))
    (->> (.exec db #js {:sql "select addr, addresses from kvs"
                        :rowMode "array"})
         bean/->clj
         (map (fn [[addr addresses]]
                {:addr addr :addresses addresses})))))

(defn- kvs-parent->children
  [db]
  (->> (kvs-rows db)
       (map (fn [{:keys [addr addresses]}]
              [addr (parse-addresses addresses)]))
       (into {})))

(defn- walk-addresses
  "Iterative reachability walk from `roots` through `addr->children`."
  [roots addr->children]
  (loop [stack (vec (remove nil? roots))
         seen #{}]
    (if (empty? stack)
      seen
      (let [addr (peek stack)
            stack' (pop stack)]
        (if (contains? seen addr)
          (recur stack' seen)
          (recur (into stack' (addr->children addr))
                 (conj seen addr)))))))

(defn unused-addresses
  "KVS addresses not reachable from Datascript index roots."
  [db]
  (let [schema (read-root-schema db)
        set-addresses #{(:eavt schema) (:aevt schema) (:avet schema)}
        internal-addresses (conj set-addresses 0 1)
        parent->children (kvs-parent->children db)
        used (->> (walk-addresses set-addresses parent->children)
                  (set/union internal-addresses))]
    (set/difference (set (keys parent->children)) used)))

(defn- delete-batch-sql
  [n]
  (str "DELETE FROM kvs WHERE addr IN ("
       (string/join "," (repeat n "?"))
       ")"))

(defn- delete-addrs-native!
  [^js db addrs]
  (let [run (.transaction
             db
             (fn [batch-addrs]
               (doseq [batch (partition-all delete-batch-size batch-addrs)]
                 (let [^js stmt (.prepare db (delete-batch-sql (count batch)))]
                   (.apply (.-run stmt) stmt (to-array batch))))))]
    (run addrs)))

(defn- delete-addrs-exec!
  [^js db addrs]
  (.transaction
   db
   (fn [tx]
     (doseq [batch (partition-all delete-batch-size addrs)]
       (.exec tx #js {:sql (delete-batch-sql (count batch))
                      :bind (into-array batch)})))))

(defn- delete-unused-addrs!
  [db addrs]
  (when (seq addrs)
    (if (native-sqlite? db)
      (delete-addrs-native! db addrs)
      (delete-addrs-exec! db addrs))))

(defn gc-kvs-table!
  "Remove kvs rows unreachable from index roots. One walk; batched deletes.
  Returns {:total :deleted}. `opts` is accepted for caller compatibility."
  ([db]
   (gc-kvs-table! db nil))
  ([^js db _opts]
   (when db
     (let [total (kvs-count db)
           unused (unused-addresses db)
           deleted (count unused)]
       (when (pos? deleted)
         (delete-unused-addrs! db unused))
       {:total total :deleted deleted}))))

(defn gc-kvs-table-node-version!
  "Node/CLI entry point. Always uses the reachability walk."
  [^js db _walk?]
  (gc-kvs-table! db))

(defn ensure-no-garbage
  [^js db]
  (empty? (unused-addresses db)))
