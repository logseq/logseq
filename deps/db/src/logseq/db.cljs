(ns logseq.db
  "Main namespace for db fns. All fns are only for DB graphs"
  (:require [clojure.set :as set]
            [clojure.string :as string]
            [clojure.walk :as walk]
            [datascript.conn :as dc]
            [datascript.core :as d]
            [datascript.storage :as storage]
            [datascript.impl.entity :as de]
            [logseq.common.config :as common-config]
            [logseq.common.defkeywords :refer [defkeyword]]
            [logseq.common.plural :as common-plural]
            [logseq.common.util :as common-util]
            [logseq.common.uuid :as common-uuid]
            [logseq.db.common.delete-blocks :as delete-blocks] ;; Load entity extensions
            [logseq.db.common.entity-plus :as entity-plus]
            [logseq.db.common.initial-data :as common-initial-data]
            [logseq.db.frontend.class :as db-class]
            [logseq.db.frontend.db :as db-db]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.frontend.validate :as db-validate]
            [logseq.db.sqlite.util :as sqlite-util]
            [logseq.common.log :as log])
  (:refer-clojure :exclude [object?]))

(def built-in? entity-util/built-in?)
(def built-in-class-property? db-db/built-in-class-property?)
(def private-built-in-page? db-db/private-built-in-page?)

(def write-transit-str sqlite-util/write-transit-str)
(def read-transit-str sqlite-util/read-transit-str)
(def build-favorite-tx db-db/build-favorite-tx)

(defonce *transact-fn (atom nil))
(defonce *transact-invalid-callback (atom nil))
(defonce *transact-pipeline-fn (atom nil))
(defonce *debounce-fn (atom nil))
(def ^:dynamic *batch-tx-report?* false)

(defn register-transact-fn!
  [f]
  (when f (reset! *transact-fn f)))
(defn register-transact-invalid-callback-fn!
  [f]
  (when f (reset! *transact-invalid-callback f)))
(defn register-transact-pipeline-fn!
  [f]
  (when f (reset! *transact-pipeline-fn f)))
(defn register-debounce-fn!
  [f]
  (when f (reset! *debounce-fn f)))

(defn- remove-temp-block-data
  [tx-data]
  (let [remove-block-temp-f (fn [m]
                              (->> (remove (fn [[k _v]]
                                             (or (= :block/properties k)
                                                 (= "block.temp" (namespace k)))) m)
                                   (into {})))]
    (keep (fn [data]
            (cond
              (map? data)
              (cond->
               (remove-block-temp-f data)
                (seq (:block/refs data))
                (update :block/refs (fn [refs]
                                      (map (fn [ref]
                                             (if (map? ref) (remove-block-temp-f ref) ref)) refs))))
              (and (vector? data)
                   (contains? #{:db/add :db/retract} (first data))
                   (> (count data) 2)
                   (keyword? (nth data 2))
                   (= "block.temp" (namespace (nth data 2))))
              nil
              :else
              data))
          tx-data)))

(defn entity->db-id
  [tx-data]
  (walk/prewalk
   (fn [f]
     (if (de/entity? f)
       (if-let [id (:db/id f)]
         id
         (throw (ex-info "ldb/transact! doesn't support Entity"
                         {:entity f
                          :tx-data tx-data})))
       f))
   tx-data))

(defn- throw-if-block-is-own-parent!
  [tx-data]
  (when-let [d (some (fn [d] (when (and (:added d)
                                        (= :block/parent (:a d))
                                        (= (:e d) (:v d)))
                               d))
                     tx-data)]
    (throw (ex-info "Block can't be its own parent"
                    {:db/id (:e d)
                     :tx-count (count tx-data)}))))

(defn- throw-if-page-has-block-parent!
  [db tx-data]
  (when (some (fn [d] (and (:added d)
                           (= :block/parent (:a d))
                           (let [entity (d/entity db (:e d))
                                 parent (:block/parent entity)]
                             (and (entity-util/page? entity)
                                  (= (:v d) (:db/id parent))
                                  (not (entity-util/page? (d/entity db (:v d)))))))) tx-data)
    (throw (ex-info "Page can't have block as parent"
                    {:tx-count (count tx-data)}))))

(comment
  (defn debounced-store-db
   [conn]
   (when-some [_storage (storage/storage @conn)]
     (when-not (:batch-tx? @conn)
       (let [f (if (exists? js/process)
                 d/store
                 (or @*debounce-fn d/store))]
         (f @conn))))))

(defn- should-run-transact-pipeline?
  [conn db tx-meta]
  (and (entity-plus/db-based-graph? db)
       (not
        (or (:rtc-download-graph? tx-meta)
            (:reset-conn! tx-meta)
            (:initial-db? tx-meta)
            (:skip-validate-db? tx-meta false)
            ;; used by `batch-transact-with-temp-conn!`
            (:skip-validate-db? @conn)
            (:logseq.graph-parser.exporter/new-graph? tx-meta)
            ;; Finalize already wrote :block/refs; skip pipeline rebuild.
            (:transact-new-graph-refs? tx-meta)))))

(defn- error->log-str
  [error]
  (or (ex-message error)
      (when (instance? js/Error error)
        (.-message error))
      (when (string? error) error)
      (try (pr-str error)
           (catch :default _ "[unprintable error]"))))

(defn- transact-failed-log-data
  [tx-meta tx-data error]
  (cond-> {:tx-meta tx-meta
           :tx-count (count tx-data)
           :error (error->log-str error)}
    (map? (ex-data error))
    (assoc :error-data (select-keys (ex-data error) [:code :error :path :entity-id]))))

(defn- invalid-tx-log-data
  [tx-meta tx-data errors tx-report]
  {:tx-meta tx-meta
   :tx-count (count tx-data)
   :pipeline-tx-count (count (:tx-data tx-report))
   :error-count (count errors)
   :errors errors})

(defn- throw-invalid-tx!
  [tx-meta tx-data errors tx-report]
  ;; notify ui
  (when-let [f @*transact-invalid-callback]
    (f tx-report errors))
  (let [debug-data (invalid-tx-log-data tx-meta tx-data errors tx-report)]
    (log/error :invalid-data debug-data)
    (throw (ex-info "DB write failed with invalid data" debug-data))))

(defn- tail-max-tx
  "The largest tx among the datoms of the stored tail restore-conn replayed."
  [conn]
  (reduce (fn [max-tx datoms]
            (reduce (fn [max-tx datom] (max max-tx (:tx datom))) max-tx datoms))
          0
          (:tx-tail @(:atom conn))))

(defn restore-storage-conn
  "Restores a datascript connection from `storage`, or nil when it holds no db.
  A restore replays each stored tail entry (the datoms of 1 transact!) and
  sets :max-tx to the tx of its first datom. A transaction the worker
  pipeline extends spans several tx ids (1 d/with each) in 1 entry, and the
  replayed datoms keep their own tx ids, so the restored :max-tx fell short
  of the one the graph had: the next transaction took a tx id the graph's
  datoms already carried, and the checksum, stored with the :max-tx it
  covers, was recomputed on every such reopen. Take the largest tx of the
  tail's datoms."
  [storage]
  (when-let [conn (d/restore-conn storage)]
    (let [max-tx (tail-max-tx conn)]
      (when (> max-tx (:max-tx @conn))
        (swap! conn assoc :max-tx max-tx))
      conn)))

(defkeyword ::reload-required? "A failed store could not be read back. Reload before the next write.")

(defn reload-conn-from-storage!
  "Reloads a stored connection in place, preserving listeners. Call after any
  enclosing storage transaction has rolled back. Returns nil for an in-memory conn."
  [conn]
  (when-some [storage (storage/storage @conn)]
    (let [restored (or (restore-storage-conn storage)
                       (throw (ex-info "Stored connection has no root to restore" {})))]
      (swap! (:atom conn)
             (fn [state]
               (merge (dissoc state ::reload-required?)
                      (select-keys @(:atom restored) [:db :tx-tail :db-last-stored])))))))

(defn- ensure-storage-ready!
  [conn]
  (when (::reload-required? @(:atom conn))
    (reload-conn-from-storage! conn)))

(defn- recover-from-store-failure!
  "A store that throws, in any storage and at any point, leaves the in-memory
  db ahead of or apart from what the storage holds. Its b-tree nodes can be
  marked as stored without their rows on disk, so the next store would write
  a root that points at missing rows, and its tail bookkeeping no longer
  matches the stored root. Continue from what the storage holds."
  [conn db-before]
  (try
    (reload-conn-from-storage! conn)
    (catch :default e
      ;; Keep the last known snapshot for reads. Only storage can tell us
      ;; whether the failed write actually committed.
      (swap! (:atom conn) assoc :db db-before ::reload-required? true)
      (log/error :reload-conn-from-storage-failed {:error (str e)}))))

(defn- transact-sync
  [conn tx-data tx-meta]
  (try
    (loop []
      (let [db @conn
            run-pipeline? (should-run-transact-pipeline? conn db tx-meta)
            pipeline-f (when run-pipeline? @*transact-pipeline-fn)
            report (d/with db tx-data (if run-pipeline? tx-meta (dissoc tx-meta :skip-store?)))
            tx-report (if pipeline-f (pipeline-f report) report)
            ;; Derived properties must never be stored, even during imports or
            ;; temporary transactions that skip schema validation.
            _ (when (some #(and (= :block/properties (:a %)) (:added %)) (:tx-data tx-report))
                (throw (ex-info ":block/properties is a derived attribute" {})))
            validate-db? (and run-pipeline? (not (and (:rtc-tx? tx-meta) (:db-migrate? tx-meta))))
            _ (when validate-db?
                (throw-if-page-has-block-parent! (:db-after tx-report) (:tx-data tx-report))
                (throw-if-block-is-own-parent! (:tx-data tx-report)))
            [validate-result errors] (if (and validate-db? (not (:fix-db? tx-meta)))
                                       (db-validate/validate-tx-report tx-report nil)
                                       [true nil])]
        (cond
          (not validate-result)
          (if (identical? db @conn)
            (throw-invalid-tx! tx-meta tx-data errors tx-report)
            (recur))

          ;; DataScript also stores the report and calls listeners on a no-op.
          (or (not run-pipeline?) (seq (:tx-data tx-report)))
          (if (compare-and-set! conn db (:db-after tx-report))
            (do
              (try
                (dc/store-after-transact! conn tx-report)
                (catch :default e
                  (recover-from-store-failure! conn db)
                  (throw e)))
              (dc/run-callbacks conn tx-report)
              tx-report)
            (recur))

          :else
          tx-report)))
    (catch :default e
      (when-not (or (:db-sync/suppress-transact-failed-log? tx-meta)
                    (and (:db-sync/suppress-stale-rebase-transact-failed-log? tx-meta)
                         (= :entity-id/missing (:error (ex-data e)))))
        (log/error :transact-failed (transact-failed-log-data tx-meta tx-data e)))
      (throw e))))

(defn transact!
  "`repo-or-conn`: repo for UI thread and conn for worker/node"
  ([repo-or-conn tx-data]
   (transact! repo-or-conn tx-data nil))
  ([repo-or-conn tx-data tx-meta]
   (when-not (string? repo-or-conn)
     (ensure-storage-ready! repo-or-conn))
   (let [expand-tx? (and (not (string? repo-or-conn))
                         (not (:replay-datoms? tx-meta)))
         tx-data (->> tx-data
                      entity->db-id
                      (map (fn [m]
                             (if (map? m)
                               (cond->
                                (dissoc m :block/children :block/meta :block/top? :block/bottom? :block/anchor
                                        :block/level :block/container :db/other-tx
                                        :block/unordered)
                                 (not @*transact-fn)
                                 (dissoc :block.temp/load-status))
                               m)))
                      (remove-temp-block-data)
                      (remove (fn [m] (and (map? m) (= (:db/ident m) :block/path-refs))))
                      (common-util/fast-remove-nils)
                      (remove (fn [m] (or ;; db/id
                                       (integer? m)
                                       (empty? m)))))
         tx-data (if expand-tx?
                   (delete-blocks/expand-delete-blocks-tx @repo-or-conn tx-data tx-meta)
                   tx-data)
         delete-blocks-tx (when expand-tx?
                            (delete-blocks/update-refs-history @repo-or-conn tx-data tx-meta))
         tx-data (concat tx-data delete-blocks-tx)
         tx-meta (dissoc tx-meta :replay-datoms?)]

     ;; Ensure worker can handle the request sequentially (one by one)
     ;; Because UI assumes that the in-memory db has all the data except the last one transaction
     (when (seq tx-data)

       ;; (prn :debug :transact :sync? (= d/transact! (or @*transact-fn d/transact!)) :tx-meta tx-meta)
       ;; (cljs.pprint/pprint tx-data)
       ;; (js/console.trace)

       (let [tx-meta (cond-> tx-meta
                       *batch-tx-report?*
                       (assoc :batch-tx-report? true))]
         (if-let [transact-fn @*transact-fn]
           (transact-fn repo-or-conn tx-data tx-meta)
           (transact-sync repo-or-conn tx-data tx-meta)))))))

(defn- make-conn [db opts]
  ;; `datascript.conn/->Conn` is not exposed in nbb runtime.
  ;; Start from a fresh conn and merge the desired internal state.
  (let [conn (d/create-conn (:schema db))]
    (swap! (:atom conn) merge opts)
    conn))

(defn- conn-from-db
  "Forked conn-from-db to not invoke `d/store`, it's unsafe to store during nested batch tx."
  [db]
  (if-some [_storage (storage/storage db)]
    (make-conn
     db
     {:db db
      :tx-tail []
      :db-last-stored db})
    (make-conn db {:db db})))

(defn temp-conn-from-db
  "Create an isolated in-memory conn from `db` that can read storage-backed data without storing writes."
  [db]
  (doto (conn-from-db db)
    (swap! assoc
           :skip-store? true
           :skip-validate-db? true)))

(defn- datoms->tx-ops
  "Convert collected Datoms into add/retract ops without their inner tx ids.

  Datascript inserts a Datom with its own :tx and increments :max-tx once per
  transact!. Replaying inner Datoms would leave :max-tx behind those txs, so the
  next transact! could reuse a tx id an existing datom already carries."
  [datoms]
  (mapv (fn [d]
          [(if (:added d) :db/add :db/retract) (:e d) (:a d) (:v d)])
        datoms))

(defn batch-transact-with-temp-conn!
  "Run batched tx work against a temporary conn, then apply all collected tx-data
  to `conn` with a single final `transact!`.

  Semantics:
  - Uses `d/conn-from-db` so batch work runs on an isolated in-memory conn.
  - Temp conn can still read from storage-backed db state, but cannot write to disk
    (`:skip-store? true`).
  - Defers db validation during inner batch ops (`:skip-validate-db? true`), then
    validates on the final `transact!` to `conn`.
  - Replays collected changes as add/retract ops so the final transact! stamps
    one new tx id. Inner temp-conn tx ids are not preserved. Replay skips
    delete-blocks expansion because the collected Datoms are already expanded.
  - Supports nested usage.

  Notes:
  - `batch-tx-fn` is called as `(batch-tx-fn temp-conn *batch-tx-data)`.
  - `listen-db` (if provided) receives each intermediate tx-report from temp conn.
  - `transform-tx-meta` runs after the batch body to finalize operation metadata.
  - Do not rely on returned tx-report shape for undo/redo behavior."
  [conn tx-meta batch-tx-fn & {:keys [listen-db before-commit transform-tx-meta]
                             :or {transform-tx-meta identity}}]
  (ensure-storage-ready! conn)
  (let [temp-conn (temp-conn-from-db @conn)
        *batch-tx-data (volatile! [])
        *complete? (volatile! false)]
    ;; can read from disk, write is disallowed
    (swap! temp-conn assoc
           :batch-tx? true
           :skip-validate-db? true)
    (d/listen! temp-conn ::temp-conn-batch-tx
               (fn [{:keys [tx-data] :as tx-report}]
                 (vswap! *batch-tx-data into tx-data)
                 (when (fn? listen-db)
                   (listen-db tx-report))))
    (try
      (batch-tx-fn temp-conn *batch-tx-data)
      (when (fn? before-commit)
        (before-commit))
      (vreset! *complete? true)
      (let [tx-data @*batch-tx-data]
        (when (and @*complete? (seq tx-data))
          ;; transact tx-data to `conn` and validate db
          (transact! conn
                     (datoms->tx-ops tx-data)
                     (assoc (transform-tx-meta tx-meta) :replay-datoms? true))))
      (finally
        (d/unlisten! temp-conn ::temp-conn-batch-tx)
        (reset! temp-conn nil)
        (vreset! *batch-tx-data nil)))))

(defn- batch-transact-listen!
  [conn *tx-data listen-db]
  (d/listen! conn ::batch-tx
             (fn [tx-report]
               (swap! *tx-data into (:tx-data tx-report))
               (when (fn? listen-db)
                 (listen-db tx-report)))))

(defn- batch-transact-cleanup!
  [conn]
  (d/unlisten! conn ::batch-tx)
  (swap! conn dissoc :skip-store? :batch-tx?))

(defn batch-transact!
  "Run batched tx work on `conn` and persist once at the end.
  Not nestable; throws when called inside another `:batch-tx?`."
  [conn tx-meta batch-tx-fn & {:keys [listen-db]}]
  (ensure-storage-ready! conn)
  (let [db-before @conn
        *tx-data (atom [])
        ;; Once storage takes over, recovery or a successful store determines
        ;; the connection state, even if a listener then throws.
        *store-attempted? (volatile! false)]
    (try
      (when (:batch-tx? @conn)
        (throw (ex-info "batch-transact! can't be nested called" {:tx-meta tx-meta})))
      (batch-transact-listen! conn *tx-data listen-db)
      (swap! conn assoc :skip-store? true :batch-tx? true)
      (binding [*batch-tx-report?* true]
        (batch-tx-fn conn))
      (batch-transact-cleanup! conn)
      (when-some [_storage (storage/storage @conn)]
        (vreset! *store-attempted? true)
        (try
          (d/store @conn)
          (catch :default e
            (recover-from-store-failure! conn db-before)
            (throw e)))
        ;; batch-transact! bypasses conn/store-after-transact!, so keep tail bookkeeping in sync
        ;; with the just-persisted root snapshot.
        (swap! (:atom conn) assoc
               :tx-tail []
               :db-last-stored @conn))
      (let [batch-tx-data @*tx-data
            _ (reset! *tx-data nil)
            tx-report {:db-before db-before
                       :db-after @conn
                       :tx-meta (assoc tx-meta :batch-final-tx-report? true)
                       :tx-data batch-tx-data}]
        (dc/run-callbacks conn tx-report)
        tx-report)
      (catch :default e
        (log/error e)
        (when-not @*store-attempted?
          (reset! conn db-before))
        (throw e))
      (finally
        (batch-transact-cleanup! conn)
        (reset! *tx-data nil)))))

(def page? entity-util/page?)
(def internal-page? entity-util/internal-page?)
(def class? entity-util/class?)
(def property? entity-util/property?)
(def closed-value? entity-util/closed-value?)
(def journal? entity-util/journal?)
(def hidden? entity-util/hidden?)
(def recycled? entity-util/recycled?)
(def some-parent entity-util/some-parent)
(def object? entity-util/object?)
(def asset? entity-util/asset?)
(def public-built-in-property? db-property/public-built-in-property?)
(def get-entity-types entity-util/get-entity-types)
(def internal-tags db-class/internal-tags)
(def private-tags db-class/private-tags)
(def private-tag-titles db-class/private-tag-titles)
(def private-create-page-tag? db-class/private-create-page-tag?)
(def extends-hidden-tags db-class/extends-hidden-tags)
(def hidden-tags db-class/hidden-tags)

(defn sort-by-order
  [blocks]
  (sort-by :block/order blocks))

(defn- get-block-and-children-aux
  [entity & {:keys [include-property-block?]
             :or {include-property-block? false}
             :as opts}]
  (if-let [children (sort-by-order
                     (if include-property-block?
                       (let [children (entity-plus/lookup-kv-then-entity entity :block/_raw-parent)]
                         (concat children
                                 (keep (fn [c] (:logseq.property/query c)) children)))
                       (entity-plus/lookup-kv-then-entity entity :block/_parent)))]
    (cons entity (mapcat #(get-block-and-children-aux % opts) children))
    [entity]))

(defn get-block-and-children
  [db block-uuid & {:as opts}]
  (when-let [e (d/entity db [:block/uuid block-uuid])]
    (get-block-and-children-aux e opts)))

(defn get-page-blocks
  "Return blocks of the designated page, without using cache.
   page-id - eid"
  [db page-id & {:keys [pull-keys]
                 :or {pull-keys '[*]}}]
  (when page-id
    (let [datoms (d/datoms db :avet :block/page page-id)
          block-eids (mapv :e datoms)]
      (d/pull-many db pull-keys block-eids))))

(defn get-page-blocks-count
  [db page-id]
  (count (d/datoms db :avet :block/page page-id)))

(defn- get-block-children-or-property-children
  [block parent]
  (let [from-property (:logseq.property/created-from-property block)
        closed-property (:block/closed-value-property block)]
    (sort-by-order (cond
                     closed-property
                     (mapcat :block/_closed-value-property closed-property)

                     from-property
                     (filter (fn [e]
                               (= (:db/id (:logseq.property/created-from-property e))
                                  (:db/id from-property)))
                             (:block/_raw-parent parent))

                     :else
                     (:block/_parent parent)))))

(defn- get-right-sibling-for-property-children
  [block parent]
  (assert (or (de/entity? block) (nil? block)))
  (let [children (get-block-children-or-property-children block parent)
        right (some (fn [child] (when (> (compare (:block/order child) (:block/order block)) 0) child)) children)]
    (when (not= (:db/id right) (:db/id block))
      right)))

(defn- get-ordinary-sibling
  [block direction]
  (let [db (.-db block)
        parent-id (:db/id (:block/parent block))
        block-order (:block/order block)
        [eligible? closer?] (case direction
                              :left [neg? pos?]
                              :right [pos? neg?])
        [sibling-id _]
        (reduce (fn [[_ best-order :as best] datom]
                  (let [child-id (:e datom)
                        child-order (some-> (d/datoms db :eavt child-id :block/order) first :v)]
                    (if (and child-order
                             (eligible? (compare child-order block-order))
                             (not (seq (d/datoms db :eavt child-id :logseq.property/created-from-property)))
                             (not (seq (d/datoms db :eavt child-id :block/closed-value-property)))
                             (or (nil? best-order)
                                 (closer? (compare child-order best-order))))
                      [child-id child-order]
                      best)))
                [nil nil]
                (d/datoms db :avet :block/parent parent-id))]
    (when sibling-id
      (d/entity db sibling-id))))

(defn get-right-sibling
  [block]
  (assert (or (de/entity? block) (nil? block)))
  (when-let [parent (:block/parent block)]
    (cond
      (:block/closed-value-property block)
      (get-right-sibling-for-property-children block parent)

      (:logseq.property/created-from-property block)
      (get-right-sibling-for-property-children block parent)

      :else
      (get-ordinary-sibling block :right))))

(defn- get-left-sibling-for-property-children
  [block parent]
  (assert (or (de/entity? block) (nil? block)))
  (let [children (reverse (get-block-children-or-property-children block parent))
        left (some (fn [child] (when (< (compare (:block/order child) (:block/order block)) 0) child)) children)]
    (when (not= (:db/id left) (:db/id block))
      left)))

(defn get-left-sibling
  [block]
  (assert (or (de/entity? block) (nil? block)))
  (when-let [parent (:block/parent block)]
    (cond
      (:block/closed-value-property block)
      (get-left-sibling-for-property-children block parent)

      (:logseq.property/created-from-property block)
      (get-left-sibling-for-property-children block parent)

      :else
      (get-ordinary-sibling block :left))))

(defn get-down
  [block]
  (assert (or (de/entity? block) (nil? block)))
  (first (sort-by-order (:block/_parent block))))

(defn get-pages
  [db]
  (->> (d/q
        '[:find ?page-title
          :where
          [?page :block/name ?page-name]
          [(get-else $ ?page :block/title ?page-name) ?page-title]]
        db)
       (map first)
       (remove hidden?)))

(def get-first-page-by-name common-initial-data/get-first-page-by-name)

(defn page-exists?
  "Returns all page db ids that given title and one of the given `tags`."
  [db page-name tags]
  (when page-name
    (let [tags' (if (coll? tags) (set tags) #{tags})]
        ;; Classes and properties are case sensitive and can be looked up
        ;; as such in case-sensitive contexts e.g. no Page
      (if (and (seq tags') (every? #{:logseq.class/Tag :logseq.class/Property} tags'))
        (seq
         (d/q
          '[:find [?p ...]
            :in $ ?name [?tag-ident ...]
            :where
            [?p :block/title ?name]
            [?p :block/tags ?tag]
            [?tag :db/ident ?tag-ident]]
          db
          page-name
          tags'))
        ;; TODO: Decouple db graphs from file specific :block/name
        (seq
         (d/q
          '[:find [?p ...]
            :in $ ?name [?tag-ident ...]
            :where
            [?p :block/name ?name]
            [?p :block/tags ?tag]
            [?tag :db/ident ?tag-ident]]
          db
          (common-util/page-name-sanity-lc page-name)
          tags'))))))

(defn get-page
  "Get a page given its unsanitized name or uuid"
  [db page-id-name-or-uuid]
  (when db
    (if (number? page-id-name-or-uuid)
      (d/entity db page-id-name-or-uuid)
      (if-let [id (if (uuid? page-id-name-or-uuid) page-id-name-or-uuid
                      (parse-uuid page-id-name-or-uuid))]
        (d/entity db [:block/uuid id])
        (d/entity db (get-first-page-by-name db (name page-id-name-or-uuid)))))))

(defn get-journal-page
  "Get a journal page given its unsanitized name.
   This will be useful for DB graphs later as we can switch to a different lookup
   approach for journals e.g. like get-built-in-page"
  [db page-name]
  (when db
    (d/entity db (get-first-page-by-name db page-name))))

(defn get-journal-page-by-day
  "Get a journal page given its :block/journal-day value."
  [db journal-day]
  (when (and db journal-day)
    (when-let [eid (some-> (first (d/datoms db :avet :block/journal-day journal-day))
                           :e)]
      (d/entity db eid))))

(def get-built-in-page db-db/get-built-in-page)

(def library? db-db/library?)
(defn get-library-page
  [db]
  (get-built-in-page db common-config/library-page-name))

(defn get-case-page
  "Case sensitive version of get-page. For use with DB graphs"
  [db page-name-or-uuid]
  (when db
    (if-let [id (if (uuid? page-name-or-uuid) page-name-or-uuid
                    (parse-uuid page-name-or-uuid))]
      (d/entity db [:block/uuid id])
      (d/entity db (common-initial-data/get-first-page-by-title db page-name-or-uuid)))))

(defn page-empty?
  "Whether a page is empty. Does it has a non-page block?
  `page-id` could be either a string or a db/id."
  [db page-id]
  (let [page-id (if (string? page-id)
                  (get-first-page-by-name db page-id)
                  page-id)
        page (d/entity db page-id)]
    (empty? (:block/_parent page))))

(defn get-first-child
  [db id]
  (first (sort-by-order (:block/_parent (d/entity db id)))))

(defn get-orphaned-pages
  [db {:keys [pages empty-ref-f built-in-pages-names]
       :or {empty-ref-f (fn [page] (zero? (count (:block/_refs page))))
            built-in-pages-names #{}}}]
  (let [pages (->> (or pages (get-pages db))
                   (remove nil?))
        built-in-pages (set (map string/lower-case built-in-pages-names))
        orphaned-pages (->>
                        (map
                         (fn [page]
                           (when-let [page (get-page db page)]
                             (let [name' (:block/name page)]
                               (and
                                (empty-ref-f page)
                                (or
                                 (page-empty? db (:db/id page))
                                 (let [first-child (get-first-child db (:db/id page))
                                       children (:block/_page page)]
                                   (and
                                    first-child
                                    (= 1 (count children))
                                    (contains? #{"" "-" "*"} (string/trim (:block/title first-child))))))
                                (not (contains? built-in-pages name'))
                                (not (property? page))
                                 ;; a/b/c might be deleted but a/b/c/d still exists (for backward compatibility)
                                (not (and (string/includes? name' "/")
                                          (not (journal? page))))
                                (not (:block/properties page))
                                page))))
                         pages)
                        (remove false?)
                        (remove nil?)
                        (remove hidden?))]
    orphaned-pages))

(defn has-children?
  [db block-id]
  (let [eid (if (uuid? block-id) [:block/uuid block-id] block-id)]
    (some? (:block/_parent (d/entity db eid)))))

(defn- collapsed-and-has-children?
  [db block]
  (and (:block/collapsed? block) (has-children? db (:block/uuid block))))

(defn get-block-last-direct-child-id
  "Notice: if `not-collapsed?` is true, will skip searching for any collapsed block."
  ([db db-id]
   (get-block-last-direct-child-id db db-id false))
  ([db db-id not-collapsed?]
   (when-let [block (d/entity db db-id)]
     (when (if not-collapsed?
             (not (collapsed-and-has-children? db block))
             true)
       (let [children (sort-by :block/order (:block/_parent block))]
         (:db/id (last children)))))))

(defn get-children
  "Doesn't include nested children."
  ([block-entity]
   (get-children nil block-entity))
  ([db block-entity-or-eid]
   (when-let [parent (cond
                       (number? block-entity-or-eid)
                       (d/entity db block-entity-or-eid)
                       (uuid? block-entity-or-eid)
                       (d/entity db [:block/uuid block-entity-or-eid])
                       :else
                       block-entity-or-eid)]
     (sort-by-order (:block/_parent parent)))))

(defn get-block-parents
  "Returns parents entities"
  [db block-id & {:keys [depth] :or {depth 100}}]
  (loop [block-id block-id
         parents' (list)
         d 1]
    (if (> d depth)
      parents'
      (if-let [parent (:block/parent (d/entity db [:block/uuid block-id]))]
        (recur (:block/uuid parent) (conj parents' parent) (inc d))
        parents'))))

(def get-block-children-ids common-initial-data/get-block-children-ids)
(def get-block-full-children-ids common-initial-data/get-block-full-children-ids)

(defn- block-order-path
  "The :block/order keys from the page's top-level children down to `block`,
   sorted root-first. Comparing two paths lexicographically gives the same
   relative order as a full preorder traversal of the page.
   Returns nil when `block` isn't reachable from the page through :block/_parent
   (e.g. property-created blocks)."
  [page-id block]
  (loop [block block
         path ()]
    (if (or (:logseq.property/created-from-property block)
            (:block/closed-value-property block))
      nil
      (let [parent (:block/parent block)
            path (cons (:block/order block) path)]
        (cond
          (nil? parent)
          nil

          (= page-id (:db/id parent))
          (vec path)

          :else
          (recur parent path))))))

(defn- compare-order-paths
  [path-1 path-2]
  (loop [path-1 (seq path-1)
         path-2 (seq path-2)]
    (cond
      (and (nil? path-1) (nil? path-2)) 0
      (nil? path-1) -1
      (nil? path-2) 1
      :else (let [c (compare (first path-1) (first path-2))]
              (if (zero? c)
                (recur (next path-1) (next path-2))
                c)))))

(defn sort-page-random-blocks
  "Blocks could be non consecutive."
  [_db blocks]
  (assert (every? #(= (:block/page %) (:block/page (first blocks))) blocks) "Blocks must to be in a same page.")
  (let [page-id (:db/id (:block/page (first blocks)))]
    (->> blocks
         (keep (fn [block]
                 (when-let [path (block-order-path page-id block)]
                   [path block])))
         (sort (fn [[path-1 _] [path-2 _]]
                 (compare-order-paths path-1 path-2)))
         (map second)
         (distinct))))

(defn last-child-block?
  "The child block could be collapsed."
  [db parent-id child-id]
  (when-let [child (d/entity db child-id)]
    (cond
      (= parent-id child-id)
      true

      (get-right-sibling child)
      false

      :else
      (last-child-block? db parent-id (:db/id (:block/parent child))))))

(defn- consecutive-block?
  [db block-1 block-2]
  (let [aux-fn (fn [block-1 block-2]
                 (and (= (:block/page block-1) (:block/page block-2))
                      (or
                       ;; sibling or child
                       (= (:db/id (get-left-sibling block-2)) (:db/id block-1))
                       (when-let [prev-sibling (get-left-sibling (d/entity db (:db/id block-2)))]
                         (last-child-block? db (:db/id prev-sibling) (:db/id block-1))))))]
    (or (aux-fn block-1 block-2) (aux-fn block-2 block-1))))

(defn get-non-consecutive-blocks
  [db blocks]
  (vec
   (keep-indexed
    (fn [i _block]
      (when (< (inc i) (count blocks))
        (when-not (consecutive-block? db (nth blocks i) (nth blocks (inc i)))
          (nth blocks i))))
    blocks)))

(defn new-block-id
  []
  (common-uuid/gen-uuid))

(defn get-alias-source-page
  "return the source page of an alias"
  [db alias-id]
  (when alias-id
    (first (:block/_alias (d/entity db alias-id)))))

(def get-block-alias common-initial-data/get-block-alias)

(defn page-alias-set
  [db page-id]
  (->>
   (get-block-alias db page-id)
   (set)
   (set/union #{page-id})))

(def get-block-refs-count common-initial-data/get-block-refs-count)

(defn hidden-or-internal-tag?
  [e]
  (or (entity-util/hidden? e) (db-class/internal-tags (:db/ident e))))

(defn get-all-pages
  [db]
  (->>
   (d/datoms db :avet :block/name)
   (keep (fn [d]
           (let [e (d/entity db (:e d))]
             (when-not (hidden-or-internal-tag? e)
               e))))))

(defn get-key-value
  [db key-ident]
  (assert (= "logseq.kv" (namespace key-ident)) key-ident)
  (:kv/value (d/entity db key-ident)))

(def kv sqlite-util/kv)

(defn get-graph-rtc-uuid
  [db]
  (when db (get-key-value db :logseq.kv/graph-uuid)))

(defn get-graph-local-uuid
  [db]
  (when db (get-key-value db :logseq.kv/local-graph-uuid)))

(defn get-graph-schema-version
  [db]
  (when db (get-key-value db :logseq.kv/schema-version)))

(defn get-graph-remote-schema-version
  [db]
  (when db (get-key-value db :logseq.kv/remote-schema-version)))

(defn get-graph-rtc-e2ee?
  [db]
  (when db (get-key-value db :logseq.kv/graph-rtc-e2ee?)))

(def get-all-properties db-db/get-all-properties)
(def get-class-extends db-class/get-class-extends)
(def get-classes-parents db-db/get-classes-parents)
(def get-page-parents db-db/get-page-parents)
(def get-title-with-parents db-db/get-title-with-parents)
(def class-instance? db-db/class-instance?)
(def inline-tag? db-db/inline-tag?)
(def node-display-type-classes db-db/node-display-type-classes)
(def get-class-ident-by-display-type db-db/get-class-ident-by-display-type)
(def get-display-type-by-class-ident db-db/get-display-type-by-class-ident)

(def get-recent-updated-pages common-initial-data/get-recent-updated-pages)

(def get-latest-journals common-initial-data/get-latest-journals)

(defn get-pages-relation
  [db with-journal?]
  (let [q (if with-journal?
            '[:find ?p ?ref-page
              :where
              [?block :block/page ?p]
              [?block :block/refs ?ref-page]]
            '[:find ?p ?ref-page
              :where
              [?block :block/page ?p]
              [?p :block/tags]
              (not [?p :block/tags :logseq.class/Journal])
              [?block :block/refs ?ref-page]])]
    (d/q q db)))

(defn get-all-tagged-pages
  [db]
  (d/q '[:find ?page ?tag
         :where
         [?page :block/tags ?tag]]
       db))

(defn page-in-library?
  "Check whether a `page` exists on the Library page"
  [db page]
  (when (page? page)
    (when-let [library-page (get-built-in-page db common-config/library-page-name)]
      (loop [parent (:block/parent page)]
        (cond
          (nil? parent)
          false
          (= (:db/id parent) (:db/id library-page))
          true
          :else
          (recur (:block/parent parent)))))))

(def get-class-title-with-extends db-db/get-class-title-with-extends)

(defn- bidirectional-property-attr?
  [db attr]
  (when (qualified-keyword? attr)
    (let [attr-ns (namespace attr)]
      (and (or (db-property/user-property-namespace? attr-ns)
               (db-property/plugin-property? attr))
           (when-let [property (d/entity db attr)]
             (and (= :db.type/ref (:db/valueType property))
                  (seq (:logseq.property/classes property))))))))

(defn- get-bidirectional-property-attrs
  [db]
  (->> (d/q '[:find [?a ...]
              :where
              [?property :db/ident ?a]
              [?property :db/valueType :db.type/ref]
              [?property :logseq.property/classes ?class]]
            db)
       (filter (partial bidirectional-property-attr? db))))

(defn- get-ea-by-v
  [db attrs v]
  (->> attrs
       (mapcat (fn [attr]
                 (map (fn [datom]
                        [(:e datom) attr])
                      (d/datoms db :avet attr v))))))

(defn- add-entity
  [acc class-id entity]
  (if class-id
    (update acc class-id (fnil conj #{}) entity)
    acc))

(defn- build-bidirectional-property-group
  [db [class-id entities]]
  (let [class (d/entity db class-id)]
    (when (true? (:logseq.property.class/enable-bidirectional? class))
      (let [custom-title (when-let [custom (:logseq.property.class/bidirectional-property-title class)]
                           (if (string? custom)
                             custom
                             (db-property/property-value-content custom)))
            title (if (string/blank? custom-title)
                    (common-plural/plural (:block/title class))
                    custom-title)]
        {:title title
         :class (-> (into {} class)
                    (assoc :db/id (:db/id class)))
         :entities (->> entities
                        (sort-by :block/created-at))}))))

(defn get-bidirectional-properties
  "Given a target entity id, returns a seq of maps with:
   * :class - class entity
   * :title - pluralized class title
   * :entities - node entities that reference the target via ref properties"
  [db target-id]
  (when (and db target-id
             (not (:logseq.property/created-from-property (d/entity db target-id))))
    (let [bidirectional-attrs (get-bidirectional-property-attrs db)]
      (->> (get-ea-by-v db bidirectional-attrs target-id)
           (keep (fn [[e _a]]
                   (when-let [entity (d/entity db e)]
                     (when (and (not= (:db/id entity) target-id)
                                (not (entity-util/recycled? entity))
                                (not (entity-util/class? entity))
                                (not (entity-util/property? entity)))
                       (let [classes (filter entity-util/class? (:block/tags entity))]
                         (when (seq classes)
                           (keep (fn [class-ent]
                                   (when (and (not (built-in? class-ent))
                                              (not (entity-util/recycled? class-ent)))
                                     [(:db/id class-ent) entity]))
                                 classes)))))))
           (mapcat identity)
           (reduce (fn [acc [class-ent entity]]
                     (add-entity acc class-ent entity))
                   {})
           (keep (partial build-bidirectional-property-group db))
           (sort-by (comp :block/created-at :class))))))
