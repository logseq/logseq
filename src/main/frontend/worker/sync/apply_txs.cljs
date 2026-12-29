(ns frontend.worker.sync.apply-txs
  "Pending tx and remote tx application helpers for db sync."
  (:require
   [clojure.set :as set]
   [clojure.string :as string]
   [datascript.core :as d]
   [frontend.worker.platform :as platform]
   [frontend.worker.shared-service :as shared-service]
   [frontend.worker.state :as worker-state]
   [frontend.worker.sync.assets :as sync-assets]
   [frontend.worker.sync.auth :as sync-auth]
   [frontend.worker.sync.client-op :as client-op]
   [frontend.worker.sync.const :as rtc-const]
   [frontend.worker.sync.crypt :as sync-crypt]
   [frontend.worker.sync.large-title :as sync-large-title]
   [frontend.worker.sync.presence :as sync-presence]
   [frontend.worker.sync.transport :as sync-transport]
   [frontend.worker.sync.util :as sync-util :refer [fail-fast]]
   [frontend.worker.undo-redo :as worker-undo-redo]
   [lambdaisland.glogi :as log]
   [logseq.common.util :as common-util]
   [logseq.common.version :as build-version]
   [logseq.db :as ldb]
   [logseq.db-sync.order :as sync-order]
   [logseq.db-sync.tx-sanitize :as tx-sanitize]
   [logseq.db.common.delete-blocks :as delete-blocks]
   [logseq.db.common.entity-plus :as entity-plus]
   [logseq.db.common.normalize :as db-normalize]
   [logseq.db.sqlite.util :as sqlite-util]
   [logseq.outliner.core :as outliner-core]
   [logseq.outliner.op :as outliner-op]
   [logseq.outliner.op.construct :as op-construct]
   [logseq.outliner.page :as outliner-page]
   [logseq.outliner.property :as outliner-property]
   [logseq.outliner.recycle :as outliner-recycle]
   [promesa.core :as p]
   [frontend.worker.sync.asset-db-listener :as asset-db-listener]))

(defonce *repo->latest-remote-tx (atom {}))
(defonce *repo->latest-remote-checksum (atom {}))
;; Debug-only gate to reproduce one-way sync:
;; still pull/rebase remote txs, but skip local tx batch uploads.
(defonce *repo->upload-stopped? (atom {}))

(def ^:private max-remote-apply-snapshot-retries 3)
(def ^:private remote-apply-snapshot-retry-delay-ms 50)
(def ^:private upload-response-timeout-ms (* 2 60 1000))
(def ^:private max-upload-request-datoms 5000)
(defonce ^:private *repo->large-upload-progress (atom {}))

(defn set-upload-stopped!
  [repo stopped?]
  (swap! *repo->upload-stopped? assoc repo (boolean stopped?))
  (boolean stopped?))

(defn upload-stopped?
  [repo]
  (true? (get @*repo->upload-stopped? repo)))

(declare apply-remote-txs!
         cap-upload-request-tx-entries
         commit-large-upload-progress!
         ref-attr?
         resolve-temp-id
         tx-temp-id->uuid
         reverse-local-txs!
         rebase-local-txs!
         repair-applied-txs!
         handle-local-tx!)

(defn- current-client [repo]
  (sync-presence/current-client worker-state/*db-sync-client repo))

(defn- client-ops-conn [repo]
  (sync-presence/client-ops-conn worker-state/get-client-ops-conn repo))

(defn- sync-counts [repo]
  (sync-presence/sync-counts
   {:get-datascript-conn worker-state/get-datascript-conn
    :get-client-ops-conn worker-state/get-client-ops-conn
    :get-pending-local-tx-count client-op/get-pending-local-tx-count
    :get-unpushed-asset-ops-count client-op/get-unpushed-asset-ops-count
    :get-missing-asset-upload-files sync-assets/get-missing-asset-upload-files
    :get-local-tx client-op/get-local-tx
    :get-local-checksum client-op/get-local-checksum
    :get-graph-uuid client-op/get-graph-uuid
    :latest-remote-tx @*repo->latest-remote-tx
    :latest-remote-checksum @*repo->latest-remote-checksum}
   repo))

(defn- broadcast-rtc-state! [client]
  (when client
    (shared-service/broadcast-to-clients!
     :rtc-sync-state
     (sync-presence/rtc-state-payload sync-counts client))))

(def reverse-data-ignored-attrs
  #{:block/tx-id})

(def rtc-ignored-attrs
  (set/union
   reverse-data-ignored-attrs
   rtc-const/ignore-attrs-when-syncing
   rtc-const/ignore-entities-when-init-upload
   #{:block/pre-block?}))

(defn- remove-ignored-attrs [tx-data]
  (remove (fn [d] (contains? rtc-ignored-attrs (:a d))) tx-data))

(defn- normalize-tx-data [db-after db-before tx-data]
  (->> tx-data
       remove-ignored-attrs
       (db-normalize/normalize-tx-data db-after db-before)
       (remove (fn [[_op e]]
                 (contains? rtc-const/ignore-entities-when-init-upload e)))))

(declare replay-canonical-outliner-op!
         invalid-rebase-op!)

(defn reverse-tx-data [db-before db-after tx-data]
  (->> tx-data
       reverse
       (keep (fn [[e a v t added]]
               (let [reversed-datom (d/datom e a v t (not added))]
                 ;; trick: reverse the order of `db-before` and `db-after`
                 (db-normalize/normalize-datom db-before db-after reversed-datom))))
       (db-normalize/replace-attr-retract-with-retract-entity-v2 db-after)
       db-normalize/reorder-retract-entity))

(defn normalize-rebased-pending-tx
  [{:keys [db-before db-after tx-data]}]
  {:normalized-tx-data (normalize-tx-data db-after db-before tx-data)
   :reversed-datoms (reverse-tx-data db-before db-after tx-data)})

(defn- send! [ws message]
  (sync-transport/send! sync-transport/coerce-ws-client-message ws message))

(defn- ws-open? [ws]
  (sync-transport/ws-open? ws))

(defn- ws-ready-state
  [ws]
  (when ws
    (.-readyState ws)))

(defn- outliner-op->string
  [op]
  (cond
    (keyword? op) (name op)
    (some? op) (str op)
    :else nil))

(defn- report-upload-response-timeout!
  [client request]
  (let [repo (:repo client)
        ws (:ws client)
        online? (worker-state/online?)
        ws-open-state? (ws-open? ws)]
    (when (and online? ws-open-state?)
      (let [elapsed-ms (- (common-util/time-ms) (:sent-at request))
            outliner-ops (mapv outliner-op->string (:outliner-ops request))
            outliner-op-tag (when (seq outliner-ops)
                              (string/join "," outliner-ops))
            data (cond-> {:source "db-sync"
                          :operation "upload-tx-batch"
                          :repo repo
                          :graph-id (:graph-id client)
                          :timeout-ms upload-response-timeout-ms
                          :elapsed-ms elapsed-ms
                          :tx-count (count (:tx-ids request))
                          :t-before (:t-before request)
                          :latest-remote-tx (get @*repo->latest-remote-tx repo)
                          :current-local-tx (client-op/get-local-tx repo)
                          :online? online?
                          :ws-open? ws-open-state?
                          :ws-ready-state (ws-ready-state ws)}
                   outliner-op-tag
                   (assoc :outliner-op outliner-op-tag))]
        (log/error :db-sync/upload-response-timeout
                   (assoc data :tx-ids (:tx-ids request)))
        (try
          (platform/post-message!
           (platform/current)
           :capture-error
           {:error (ex-info "Sync upload request did not get response" data)
            :payload data
            :extra (cond-> {:tx-ids (mapv str (:tx-ids request))}
                     (seq outliner-ops)
                     (assoc :outliner-ops outliner-ops))})
          (catch :default report-error
            (log/error :db-sync/report-upload-response-timeout-failed
                       {:repo repo
                        :error report-error})))))))

(defn clear-upload-response-timeout!
  [client]
  (when-let [*upload-request (:upload-request client)]
    (let [request @*upload-request]
      (when-let [timer (:timer request)]
        (js/clearTimeout timer))
      (reset! *upload-request nil)
      (some-> request (dissoc :timer)))))

(defn- start-upload-response-timeout!
  [client request]
  (when-let [*upload-request (:upload-request client)]
    (when-not (:timer @*upload-request)
      (let [request' (assoc request :sent-at (common-util/time-ms))
            timer (js/setTimeout
                   (fn []
                     (when (= request' (dissoc @*upload-request :timer))
                       (reset! *upload-request nil)
                       (report-upload-response-timeout! client request')))
                   upload-response-timeout-ms)]
        (reset! *upload-request (assoc request' :timer timer))))))

(defn ack-upload-response!
  [repo client]
  (when-let [request (clear-upload-response-timeout! client)]
    (commit-large-upload-progress! repo (:large-upload-progress request))))

(defn upload-large-title! [repo graph-id title aes-key]
  (sync-large-title/upload-large-title!
   {:repo repo
    :graph-id graph-id
    :title title
    :aes-key aes-key
    :http-base (sync-auth/http-base-url @worker-state/*db-sync-config)
    :fail-fast-f fail-fast
    :encrypt-text-value-f sync-crypt/<encrypt-text-value}))

(defn offload-large-titles [tx-data {:keys [upload-fn] :as opts}]
  (sync-large-title/offload-large-titles tx-data (assoc opts :upload-fn (or upload-fn upload-large-title!))))

(defn rehydrate-large-titles! [repo {:keys [download-fn] :as opts}]
  (sync-large-title/rehydrate-large-titles!
   repo
   (assoc opts
          :download-fn (or download-fn
                           (fn [repo* graph-id obj aes-key]
                             (sync-large-title/download-large-title!
                              {:repo repo*
                               :graph-id graph-id
                               :obj obj
                               :aes-key aes-key
                               :http-base (sync-auth/http-base-url @worker-state/*db-sync-config)
                               :fail-fast-f fail-fast
                               :decrypt-text-value-f sync-crypt/<decrypt-text-value})))
          :get-conn-f worker-state/get-datascript-conn
          :graph-e2ee?-f sync-crypt/graph-e2ee?
          :ensure-graph-aes-key-f sync-crypt/<ensure-graph-aes-key
          :fail-fast-f fail-fast)))

(defn rehydrate-large-titles-from-db! [repo graph-id]
  (sync-large-title/rehydrate-large-titles-from-db!
   repo graph-id {:get-conn-f worker-state/get-datascript-conn
                  :rehydrate-large-titles!-f rehydrate-large-titles!}))

(defn request-asset-download! [repo asset-uuid]
  (sync-assets/request-asset-download!
   repo asset-uuid
   {:current-client-f current-client
    :enqueue-asset-task-f sync-assets/enqueue-asset-task!
    :broadcast-rtc-state!-f broadcast-rtc-state!}))

(defn- derive-history-outliner-ops
  [db-before db-after tx-data tx-meta]
  (op-construct/derive-history-outliner-ops db-before db-after tx-data tx-meta))

(defn- rebase-history-ops
  [local-tx db-before]
  {:forward-ops (seq (op-construct/canonicalize-insert-ops
                     db-before (:tx local-tx) (:forward-outliner-ops local-tx)))
   :inverse-ops (seq (:inverse-outliner-ops local-tx))})

(defn- normalize-tx-data-for-rebase
  [tx-data]
  (some->> tx-data
           (mapv (fn [item]
                   (if (and (vector? item) (= 5 (count item)))
                     (let [[op e a v _t] item]
                       [op e a v])
                     item)))
           db-normalize/reorder-retract-entity))

(defn- inferred-outliner-ops?
  [tx-meta]
  (and (nil? (:outliner-ops tx-meta))
       (not (:undo? tx-meta))
       (not (:redo? tx-meta))
       (not= :batch-import-edn (:outliner-op tx-meta))))

(defn- tx-meta-outliner-op
  [{:keys [original-outliner-op outliner-op db-migrate?]}]
  (if (contains? #{:fix :db-migrate} original-outliner-op)
    original-outliner-op
    (or outliner-op (when db-migrate? :db-migrate))))

(defn- apply-tx-meta
  [remote-tx]
  (let [outliner-op (:outliner-op remote-tx)]
    (cond-> {:transact-remote? true
             :persist-op? false
             :t (:t remote-tx)}
      outliner-op
      (assoc :outliner-op outliner-op)
      (= outliner-op :db-migrate)
      (assoc :db-migrate? true
             :skip-validate-db? true))))

(declare apply-history-action!)

(defn- perf-time-ms []
  (if (and (exists? js/performance)
           (.-now js/performance))
    (.now js/performance)
    (js/Date.now)))

(defn- log-outliner-op-perf!
  [data]
  (when (and goog.DEBUG (:perf-id data))
    (log/info :db-worker/outliner-op-perf data)))

(defn- persist-local-tx!
  [repo {:keys [db-before db-after tx-data tx-meta] :as tx-report} normalized-tx-data reversed-datoms]
  (when (client-ops-conn repo)
    (let [started-at (perf-time-ms)
          tx-id (or (:db-sync/tx-id tx-meta) (random-uuid))
          now (.now js/Date)
          outliner-op (tx-meta-outliner-op tx-meta)
          {:keys [forward-outliner-ops inverse-outliner-ops]}
          (derive-history-outliner-ops db-before db-after tx-data tx-meta)
          history-at (perf-time-ms)
          inferred-outliner-ops?' (inferred-outliner-ops? tx-meta)
          {:keys [should-inc-pending?]}
          (client-op/upsert-local-tx-entry!
           repo
           {:tx-id tx-id
            :created-at now
            :pending? true
            :failed? false
            :outliner-op outliner-op
            :undo-redo (or (:db-sync/undo-redo tx-meta)
                           (cond
                             (:undo? tx-meta) :undo
                             (:redo? tx-meta) :redo
                             :else :none))
            :forward-outliner-ops forward-outliner-ops
            :inverse-outliner-ops inverse-outliner-ops
            :inferred-outliner-ops? inferred-outliner-ops?'
            :normalized-tx-data normalized-tx-data
            :reversed-tx-data reversed-datoms})
          upsert-at (perf-time-ms)]
      ;; (prn :debug :forward-outliner-ops)
      ;; (cljs.pprint/pprint forward-outliner-ops)
      ;; (prn :debug :inverse-outliner-ops)
      ;; (cljs.pprint/pprint inverse-outliner-ops)
      (worker-undo-redo/gen-undo-ops! repo tx-report tx-id
                                      {:apply-history-action! apply-history-action!})
      (let [undo-at (perf-time-ms)]
        (when should-inc-pending?
          (client-op/adjust-pending-local-tx-count! repo 1)
          (when-let [client (current-client repo)]
            (broadcast-rtc-state! client)))
        (log-outliner-op-perf!
         {:stage :persist-local-tx
          :perf-id (:ui/perf-id tx-meta)
          :outliner-op outliner-op
          :tx-count (count tx-data)
          :normalized-tx-count (count normalized-tx-data)
          :history-ms (- history-at started-at)
          :upsert-ms (- upsert-at history-at)
          :undo-ms (- undo-at upsert-at)
          :pending-ms (- (perf-time-ms) undo-at)
          :total-ms (- (perf-time-ms) started-at)})
        tx-id))))

(defn- tx-item-block-uuid
  [db v]
  (cond
    (uuid? v)
    v

    (and (vector? v) (= :block/uuid (first v)) (uuid? (second v)))
    (second v)

    (number? v)
    (some-> (d/entity db v) :block/uuid)

    :else
    nil))

(defn- tx-item-entity
  [item]
  (if (vector? item)
    (second item)
    (:e item)))

(defn- tx-item-attr
  [item]
  (if (vector? item)
    (nth item 2 nil)
    (:a item)))

(defn- tx-item-add?
  [item]
  (if (vector? item)
    (= :db/add (first item))
    (true? (:added item))))

(defn- tx-item-retract?
  [item]
  (if (vector? item)
    (= :db/retract (first item))
    (false? (:added item))))

(defn- block-uuid-lookup-ref-value
  [v]
  (when (and (vector? v)
             (= :block/uuid (first v))
             (uuid? (second v)))
    (second v)))

(defn- tx-item-ref-block-uuids
  [item]
  (when (vector? item)
    (keep block-uuid-lookup-ref-value
          [(second item) (nth item 3 nil)])))

(defn- tx-data-has-block-uuid-ref?
  [tx-data]
  (boolean
   (some (fn [item]
           (seq (tx-item-ref-block-uuids item)))
         tx-data)))

(defn- tx-item-retract-entity-block-uuid
  [item]
  (when (and (vector? item)
             (contains? #{:db/retractEntity :db.fn/retractEntity} (first item)))
    (block-uuid-lookup-ref-value (second item))))

(defn- remote-txs-retract-entity-block-uuid-suffixes
  [remote-txs]
  (-> (reduce (fn [{:keys [deleted-block-uuids suffixes]} remote-tx]
                (let [deleted-block-uuids' (into deleted-block-uuids
                                                  (keep tx-item-retract-entity-block-uuid)
                                                  (:tx-data remote-tx))]
                  {:deleted-block-uuids deleted-block-uuids'
                   :suffixes (conj suffixes deleted-block-uuids')}))
              {:deleted-block-uuids #{}
               :suffixes '()}
              (reverse remote-txs))
      :suffixes
      vec))

(defn- tx-item-missing-deleted-block-ref?
  [db deleted-block-uuids item]
  (some (fn [block-uuid]
          (and (contains? deleted-block-uuids block-uuid)
               (nil? (d/entity db [:block/uuid block-uuid]))))
        (tx-item-ref-block-uuids item)))

(defn- tx-item-missing-block-ref?
  [db created-block-uuids item]
  (some (fn [block-uuid]
          (and (not (contains? created-block-uuids block-uuid))
               (nil? (d/entity db [:block/uuid block-uuid]))))
        (tx-item-ref-block-uuids item)))

(defn- tx-item-entity-block-uuid
  ([db item]
   (tx-item-entity-block-uuid db {} item))
  ([db temp-id->uuid item]
   (when (vector? item)
     (or (get temp-id->uuid (second item))
         (tx-item-block-uuid db (second item))))))

(defn- drop-stale-deleted-block-ref-ops
  [db deleted-block-uuids tx-data]
  (let [temp-id->uuid (tx-temp-id->uuid tx-data)
        stale-entity-block-uuids (->> tx-data
                                      (keep (fn [item]
                                              (when (tx-item-missing-deleted-block-ref?
                                                     db deleted-block-uuids item)
                                                (tx-item-entity-block-uuid db temp-id->uuid item))))
                                      set)]
    (remove (fn [item]
              (contains? stale-entity-block-uuids
                         (tx-item-entity-block-uuid db temp-id->uuid item)))
            tx-data)))

(defn- drop-missing-block-ref-ops
  [db tx-data]
  (let [temp-id->uuid (tx-temp-id->uuid tx-data)
        created-block-uuids (set (vals temp-id->uuid))
        stale-entity-block-uuids (->> tx-data
                                      (keep (fn [item]
                                              (when (tx-item-missing-block-ref?
                                                     db created-block-uuids item)
                                                (tx-item-entity-block-uuid db temp-id->uuid item))))
                                      set)]
    (remove (fn [item]
              (or (tx-item-missing-block-ref? db created-block-uuids item)
                  (contains? stale-entity-block-uuids
                             (tx-item-entity-block-uuid db temp-id->uuid item))))
            tx-data)))

(defn- drop-local-reversal-stale-target-ops
  [db-before-local-reversal db tx-data]
  (let [recreated-eids (->> tx-data
                            (filter #(and (tx-item-add? %)
                                          (= :block/uuid (tx-item-attr %))))
                            (map tx-item-entity)
                            set)]
    (remove (fn [item]
              (let [eid (tx-item-entity item)]
                (and (number? eid)
                     (not (contains? recreated-eids eid))
                     (:block/uuid (d/entity db-before-local-reversal eid))
                     (nil? (:block/uuid (d/entity db eid))))))
            tx-data)))

(defn- drop-stale-adds-after-remote-entity-delete
  [tx-data]
  (let [deleted-eids (->> tx-data
                          (filter #(and (tx-item-retract? %)
                                        (= :block/uuid (tx-item-attr %))))
                          (map tx-item-entity)
                          set)
        recreated-eids (->> tx-data
                            (filter #(and (tx-item-add? %)
                                          (= :block/uuid (tx-item-attr %))))
                            (map tx-item-entity)
                            set)
        stale-eids (set/difference deleted-eids recreated-eids)]
    (remove (fn [item]
              (and (tx-item-add? item)
                   (contains? stale-eids (tx-item-entity item))))
            tx-data)))

(defn- remote-txs-db-migrate?
  [remote-txs]
  (some #(= :db-migrate (:outliner-op %)) remote-txs))

(defn- upload-tempid?
  [value]
  (or (and (integer? value) (neg? value))
      (string? value)))

(defn- cardinality-many-attr?
  [db attr]
  (= :db.cardinality/many
     (or (get-in (d/schema db) [attr :db/cardinality])
         (:db/cardinality (d/entity db attr)))))

(defn- upload-replaced-values
  "The [entity attr] pairs whose cardinality-one value the tx retracts on an
  existing entity. The server validates each request as a whole
  transaction, so such a retract sent ahead of the add of the new value
  can leave the entity without a required attribute and be rejected."
  [db tx-data]
  (into #{}
        (keep (fn [item]
                (when (and (vector? item)
                           (= :db/retract (first item))
                           (<= 4 (count item)))
                  (let [[_op entity attr] item]
                    (when (and (not (upload-tempid? entity))
                               (not (and db (cardinality-many-attr? db attr))))
                      [entity attr])))))
        tx-data))

(defn- upload-tx-item-group-keys
  "Keys of the groups an upload tx item belongs to. Items sharing a key are
  sent in one request: those of a tempid, which the server resolves within a
  request, and the retract and adds of a value in `replaced`."
  [db replaced item]
  (cond
    (and (map? item) (upload-tempid? (:db/id item)))
    #{(:db/id item)}

    (and (vector? item)
         (contains? #{:db/add :db/retract :db/cas :db.fn/cas} (first item))
         (<= 4 (count item)))
    (let [[op entity attr value] item]
      (cond-> #{}
        (upload-tempid? entity)
        (conj entity)
        (and db
             (ref-attr? db attr)
             (upload-tempid? value))
        (conj value)
        (and (contains? #{:db/add :db/retract} op)
             (contains? replaced [entity attr]))
        (conj [::value-replacement entity attr])))

    (and (vector? item)
         (contains? #{:db/retractEntity :db.fn/retractEntity} (first item))
         (= 2 (count item))
         (upload-tempid? (second item)))
    #{(second item)}

    :else
    #{}))

(defn- merge-upload-tx-ranges
  [ranges]
  (loop [remaining (sort-by first ranges)
         merged []]
    (if-let [[start end] (first remaining)]
      (if-let [[prev-start prev-end] (peek merged)]
        (if (<= start prev-end)
          (recur (next remaining)
                 (conj (pop merged) [prev-start (max prev-end end)]))
          (recur (next remaining)
                 (conj merged [start end])))
        (recur (next remaining) [[start end]]))
      merged)))

(defn- upload-group-range-by-start
  [db tx-data]
  (let [replaced (upload-replaced-values db tx-data)
        ranges-by-key
        (reduce-kv
         (fn [acc idx item]
           (reduce (fn [acc* group-key]
                     (update acc* group-key
                             (fn [[start end]]
                               [(if (some? start) (min start idx) idx)
                                (if (some? end) (max end idx) idx)])))
                   acc
                   (upload-tx-item-group-keys db replaced item)))
         {}
         tx-data)]
    (into {} (map (fn [[start end]] [start end])
                  (merge-upload-tx-ranges (vals ranges-by-key))))))

(defn- next-upload-tx-group
  [tx-data range-by-start idx]
  (if-let [end (get range-by-start idx)]
    [(inc end) (subvec tx-data idx (inc end))]
    [(inc idx) [(nth tx-data idx)]]))

(defn- next-large-upload-request-chunk
  [db tx-data start]
  (let [range-by-start (upload-group-range-by-start db tx-data)
        total (count tx-data)]
    (loop [idx start
           chunk []]
      (if (< idx total)
        (let [[next-idx group] (next-upload-tx-group tx-data range-by-start idx)
              next-count (+ (count chunk) (count group))]
          (if (and (seq chunk)
                   (> next-count max-upload-request-datoms))
            {:chunk chunk
             :next-index idx}
            (recur next-idx (into chunk group))))
        {:chunk chunk
         :next-index total}))))

(defn prepare-upload-tx-entries
  ([conn pending]
   (prepare-upload-tx-entries nil conn pending))
  ([repo conn pending]
   (let [entries (mapv (fn [{:keys [tx-id tx outliner-op]}]
                         {:tx-id tx-id
                          :outliner-op outliner-op
                          :tx-data (vec tx)})
                       pending)
         empty-tx-ids (->> entries
                           (filter (comp empty? :tx-data))
                           (mapv :tx-id))
         drop-txs (->> entries
                       (filter (comp empty? :tx-data))
                       (mapv (fn [{:keys [tx-id outliner-op]}]
                               {:tx-id tx-id
                                :outliner-op outliner-op
                                :reason :empty-tx-data})))
         tx-entries (filterv (comp seq :tx-data) entries)]
     {:tx-entries (if repo
                    (cap-upload-request-tx-entries repo (some-> conn deref) tx-entries)
                    tx-entries)
      :drop-tx-ids empty-tx-ids
      :drop-txs drop-txs})))

(defn- large-upload-progress-key
  [repo tx-id]
  [repo tx-id])

(defn- clear-large-upload-progress!
  [repo tx-ids]
  (let [progress-keys (->> tx-ids
                           (filter some?)
                           (map #(large-upload-progress-key repo %))
                           seq)]
    (when progress-keys
      (swap! *repo->large-upload-progress
             (fn [progress]
               (apply dissoc progress progress-keys))))))

(defn- large-upload-request-entry
  [repo db {:keys [tx-id tx-data] :as entry}]
  (let [total (count tx-data)
        progress-key (large-upload-progress-key repo tx-id)
        progress-start (get @*repo->large-upload-progress progress-key 0)
        start (if (< progress-start total) progress-start 0)
        {:keys [chunk next-index]} (next-large-upload-request-chunk db tx-data start)
        final? (>= next-index total)]
    (log/info :db-sync/large-upload-request-chunk
              {:repo repo
               :tx-id tx-id
               :start start
               :end next-index
               :total total
               :final? final?})
    (cond-> (assoc entry
                   :tx-data chunk
                   :large-upload-original-tx-id tx-id
                   :large-upload-next-index next-index
                   :large-upload-final? final?)
      (not final?) (dissoc :tx-id))))

(defn- cap-upload-request-tx-entries
  [repo db tx-entries]
  (loop [remaining tx-entries
         result []
         datom-count 0]
    (if-let [{:keys [tx-data] :as entry} (first remaining)]
      (let [entry-datom-count (count tx-data)
            next-datom-count (+ datom-count entry-datom-count)]
        (cond
          (and (empty? result) (> entry-datom-count max-upload-request-datoms))
          [(large-upload-request-entry repo db entry)]

          (> next-datom-count max-upload-request-datoms)
          result

          :else
          (recur (next remaining)
                 (conj result entry)
                 next-datom-count)))
      result)))

(defn- commit-large-upload-progress!
  [repo tx-entries]
  (doseq [{:keys [large-upload-original-tx-id
                  large-upload-next-index
                  large-upload-final?]} tx-entries]
    (when large-upload-original-tx-id
      (let [progress-key (large-upload-progress-key repo large-upload-original-tx-id)]
        (if large-upload-final?
          (swap! *repo->large-upload-progress dissoc progress-key)
          (swap! *repo->large-upload-progress assoc progress-key large-upload-next-index))))))

(defn- large-upload-progress
  [tx-entries]
  (->> tx-entries
       (keep (fn [{:keys [large-upload-original-tx-id
                          large-upload-next-index
                          large-upload-final?]}]
               (when large-upload-original-tx-id
                 {:large-upload-original-tx-id large-upload-original-tx-id
                  :large-upload-next-index large-upload-next-index
                  :large-upload-final? large-upload-final?})))
       vec))

(defn pending-txs
  [repo & {:keys [limit]}]
  (client-op/get-pending-local-txs repo :limit limit))

(defn- pending-tx-by-id
  [repo tx-id]
  (client-op/get-local-tx-entry repo tx-id))

(defn mark-pending-txs-false!
  [repo tx-ids]
  (when (seq tx-ids)
    (clear-large-upload-progress! repo tx-ids)
    (when-let [pending-to-remove (client-op/mark-pending-txs-false! repo tx-ids)]
      (when (pos? pending-to-remove)
        (client-op/adjust-pending-local-tx-count! repo (- pending-to-remove)))
      (when-let [client (current-client repo)]
        (broadcast-rtc-state! client)))))

(defn mark-failed-txs!
  [repo tx-ids]
  (when (seq tx-ids)
    (clear-large-upload-progress! repo tx-ids)
    (when-let [pending-to-remove (client-op/mark-failed-txs! repo tx-ids)]
      (when (pos? pending-to-remove)
        (client-op/adjust-pending-local-tx-count! repo (- pending-to-remove)))
      (when-let [client (current-client repo)]
        (broadcast-rtc-state! client)))))

(defn- local-tx-has-replay-data?
  [local-tx]
  (or (seq (:tx local-tx))
      (seq (:reversed-tx local-tx))
      (seq (:forward-outliner-ops local-tx))
      (seq (:inverse-outliner-ops local-tx))))

(defn- finish-rebased-txs!
  [repo results]
  (let [{failed :failed no-op :no-op} (group-by :status results)]
    (mark-failed-txs! repo (mapv :tx-id failed))
    (mark-pending-txs-false! repo (mapv :tx-id no-op))))

(defn- exclude-rejected-order-restorations
  [{:keys [db-after] :as tx-report} rejected-txs]
  (when tx-report
    (let [restored-orders (into #{}
                                (comp (filter #(= :fix (:outliner-op %)))
                                      (mapcat :reversed-tx)
                                      (keep (fn [[op block attr order]]
                                              (when (and (= :db/add op) (= :block/order attr))
                                                (when-let [eid (d/entid db-after block)]
                                                  [eid order])))))
                                rejected-txs)]
      ;; The rollback restores the server's orders. Do not use those restored
      ;; facts as triggers to immediately regenerate the rejected repair.
      (cond-> tx-report
        (seq restored-orders)
        (update :tx-data #(remove (fn [[e a v _ added?]]
                                    (and added? (= :block/order a)
                                         (contains? restored-orders [e v])))
                                  %))))))

(defn rollback-and-mark-failed-txs!
  [repo tx-ids]
  (let [rejected-tx-ids (->> tx-ids (filter uuid?) set)]
    (when (seq rejected-tx-ids)
      (when-let [conn (worker-state/get-datascript-conn repo)]
        (let [pending (pending-txs repo)
              rejected-and-after (->> pending
                                      (drop-while #(not (contains? rejected-tx-ids (:tx-id %))))
                                      vec)]
          (when (seq rejected-and-after)
            (let [rebase-db-before @conn
                  {rejected-txs true rebase-txs false}
                  (group-by #(contains? rejected-tx-ids (:tx-id %)) rejected-and-after)
                  *rebase-tx-reports (atom [])
                  *rebase-results (atom [])]
              (try
                (let [tx-report (ldb/batch-transact-with-temp-conn!
                                 conn
                                 {:rtc-tx? true
                                  :tx-reject-rollback? true}
                                 (fn [conn]
                                   (reverse-local-txs! conn rejected-and-after)
                                   (reset! *rebase-results
                                           (rebase-local-txs! nil conn rebase-txs rebase-db-before)))
                                 {:listen-db
                                  (fn [{:keys [tx-meta tx-data] :as tx-report}]
                                    (when (and (= :rebase (:outliner-op tx-meta))
                                               (:db-sync/rebased-local? tx-meta)
                                               (seq tx-data))
                                      (swap! *rebase-tx-reports conj tx-report)))})]
                  (doseq [tx-report @*rebase-tx-reports]
                    (handle-local-tx! repo tx-report))
                  (repair-applied-txs! conn (exclude-rejected-order-restorations tx-report rejected-txs))
                  (let [replay-tx-ids (into #{} (comp (filter local-tx-has-replay-data?)
                                                     (map :tx-id))
                                            rebase-txs)]
                    (finish-rebased-txs! repo (filter (comp replay-tx-ids :tx-id)
                                                      @*rebase-results))))
                (finally
                  (reset! *rebase-tx-reports nil)
                  (reset! *rebase-results nil)
                  (worker-undo-redo/clear-history! repo)))))))
      (mark-failed-txs! repo tx-ids))))

(defn clear-pending-txs!
  [repo]
  (mark-pending-txs-false! repo (mapv :tx-id (pending-txs repo))))

(declare expected-stale-rebase-error?
         history-action-error-reason)

(defn- expected-history-action-error-reason?
  [reason]
  (contains? #{:invalid-history-action-ops
               :invalid-history-action-tx}
             reason))

(defn- inline-history-action
  [tx-meta]
  (let [forward-outliner-ops (or (:db-sync/forward-outliner-ops tx-meta)
                                 (:forward-outliner-ops tx-meta))
        inverse-outliner-ops (or (:db-sync/inverse-outliner-ops tx-meta)
                                 (:inverse-outliner-ops tx-meta))]
    (when (and (seq forward-outliner-ops) (seq inverse-outliner-ops))
      {:outliner-op (:outliner-op tx-meta)
       :forward-outliner-ops forward-outliner-ops
       :inverse-outliner-ops inverse-outliner-ops})))

(defn ^:large-vars/cleanup-todo apply-history-action!
  [repo tx-id undo? tx-meta]
  (if-let [conn (worker-state/get-datascript-conn repo)]
    (if-let [action (or (pending-tx-by-id repo tx-id)
                        (inline-history-action tx-meta))]
      (if (= :fix (:outliner-op action))
        {:applied? false
         :reason :unsupported-history-action
         :action action}
        (let [{:keys [tx reversed-tx forward-outliner-ops inverse-outliner-ops]} action
            ops (->> (if undo? inverse-outliner-ops forward-outliner-ops)
                     (filter (fn [op-entry]
                               (and (sequential? op-entry)
                                    (contains? op-construct/semantic-outliner-ops
                                               (first op-entry)))))
                     seq)
            tx-data (-> (if undo? reversed-tx tx)
                        normalize-tx-data-for-rebase)
            ops' (if (seq ops)
                   ops
                   [[:transact [tx-data nil]]])
            history-tx-id (let [provided-history-tx-id (:db-sync/tx-id tx-meta)]
                            (if (and (uuid? provided-history-tx-id)
                                     (not= provided-history-tx-id tx-id))
                              provided-history-tx-id
                              (random-uuid)))
            tx-meta' (cond-> {:outliner-op (:outliner-op action)
                              :local-tx? true
                              :gen-undo-ops? false
                              :persist-op? true
                              :undo? undo?
                              :redo? (:redo? tx-meta)
                              :db-sync/tx-id history-tx-id
                              :db-sync/source-tx-id (or (:db-sync/source-tx-id tx-meta)
                                                        tx-id)
                              :db-sync/forward-outliner-ops (if undo?
                                                              (:inverse-outliner-ops action)
                                                              (:forward-outliner-ops action))
                              :db-sync/inverse-outliner-ops (if undo?
                                                              (:forward-outliner-ops action)
                                                              (:inverse-outliner-ops action))}
                       ;; Replayed recorded tx-data already contains the transact
                       ;; pipeline's effects for the original tx.
                       (not (seq ops))
                       (assoc :db-sync/replayed-tx-data? true))]
          ;; (prn :debug :undo? undo? :ops)
          ;; (cljs.pprint/pprint ops')
          ;; (cljs.pprint/pprint (select-keys action [:tx-id :outliner-op :forward-outliner-ops :inverse-outliner-ops]))
          ;; (prn :debug :tx-meta)
          ;; (cljs.pprint/pprint tx-meta)
        (if (seq ops')
          (try
            (when (seq ops)
              (op-construct/assert-no-numeric-entity-ids! @conn ops :history-action-ops))
            (ldb/batch-transact-with-temp-conn!
             conn
             tx-meta'
             (fn [conn]
               (doseq [op ops']
                 (replay-canonical-outliner-op! conn op nil))))
            {:applied? true
             :history-tx-id history-tx-id}
            (catch :default e
              (let [reason (history-action-error-reason e)]
                (when-not (expected-history-action-error-reason? reason)
                  (log/error ::undo-redo-failed e))
                {:applied? false
                 :reason reason
                 :action action})))
          {:applied? false :reason :unsupported-history-action
           :action action})))
      {:applied? false
       :reason :missing-history-action
       :tx-id tx-id})
    (fail-fast :db-sync/missing-db {:repo repo
                                    :op :apply-history-action})))

(defn- <upload-aes-key
  [repo client tx-entries]
  (if (and (seq tx-entries) (sync-crypt/graph-e2ee? repo))
    (p/let [aes-key (sync-crypt/<ensure-graph-aes-key repo (:graph-id client))]
      (when (nil? aes-key)
        (fail-fast :db-sync/missing-field {:repo repo :field :aes-key}))
      aes-key)
    (p/resolved nil)))

(defn- <encrypt-tx-entry
  [repo client aes-key {:keys [tx-data] :as tx-entry}]
  (p/let [tx-data* (offload-large-titles tx-data {:repo repo
                                                :graph-id (:graph-id client)
                                                :aes-key aes-key})
          tx-data** (if aes-key
                      (sync-crypt/<encrypt-tx-data aes-key tx-data*)
                      tx-data*)]
    (assoc tx-entry :tx-data tx-data**)))

(defn- tx-entry->upload-message
  [{:keys [tx-id tx-data outliner-op]}]
  (cond-> {:tx (sqlite-util/write-transit-str tx-data)}
    tx-id
    (assoc :tx-id (str tx-id))
    outliner-op
    (assoc :outliner-op outliner-op)))

(defn- send-tx-batch!
  [client local-tx tx-entries tx-entries*]
  (let [payload (mapv tx-entry->upload-message tx-entries*)
        tx-ids (into [] (keep :tx-id) tx-entries)]
    (reset! (:inflight client) tx-ids)
    (p/do!
     (send! (:ws client) {:type "tx/batch"
                          :client-revision (build-version/revision)
                          :t-before local-tx
                          :txs payload})
     (start-upload-response-timeout!
      client
      {:tx-ids tx-ids
       :outliner-ops (->> tx-entries
                          (keep :outliner-op)
                          distinct
                          vec)
       :large-upload-progress (large-upload-progress tx-entries*)
       :t-before local-tx}))))

(defn- <upload-pending-batch!
  [repo client conn local-tx]
  (let [batch (pending-txs repo {:limit 50})]
    (when (seq batch)
      (let [{:keys [tx-entries drop-tx-ids drop-txs]} (prepare-upload-tx-entries repo conn batch)]
        (when (seq drop-tx-ids)
          (log/info :db-sync/drop-tx-ids {:tx-ids drop-tx-ids
                                          :drops drop-txs})
          (mark-pending-txs-false! repo drop-tx-ids))
        (-> (p/let [aes-key (<upload-aes-key repo client tx-entries)
                    tx-entries* (p/all
                                 (mapv #(<encrypt-tx-entry repo client aes-key %)
                                       tx-entries))]
              (when (seq tx-entries)
                (send-tx-batch! client local-tx tx-entries tx-entries*)))
            (p/catch (fn [error]
                       (sync-util/set-last-sync-error! client error)
                       (log/error :db-sync/flush-pending-failed
                                  {:repo repo
                                   :error error}))))))))

(defn flush-pending!
  [repo client]
  (let [inflight @(:inflight client)
        local-tx (client-op/get-local-tx repo)
        remote-tx (get @*repo->latest-remote-tx repo)
        conn (worker-state/get-datascript-conn repo)
        ws (:ws client)
        ws-open-state? (when ws (ws-open? ws))
        online? (worker-state/online?)
        upload-stopped-state? (upload-stopped? repo)
        pending-count (client-op/get-pending-local-tx-count repo)
        ready? (and conn
                    (= local-tx remote-tx)
                    (empty? inflight)
                    ws-open-state?
                    online?
                    (not upload-stopped-state?))]
    (if ready?
      (<upload-pending-batch! repo client conn local-tx)
      (when (pos? (or pending-count 0))
        (log/info :db-sync/flush-pending-skipped
                  {:repo repo
                   :pending-local-tx-count pending-count
                   :has-db? (some? conn)
                   :local-tx local-tx
                   :remote-tx remote-tx
                   :inflight-count (count inflight)
                   :ws-open? ws-open-state?
                   :ws-ready-state (ws-ready-state ws)
                   :online? online?
                   :upload-stopped? upload-stopped-state?})))))

(defn enqueue-flush-pending!
  [repo client]
  (if-let [send-queue (:send-queue client)]
    (swap! send-queue
           (fn [prev]
             (-> (or prev (p/resolved nil))
                 (p/catch (fn [_] nil))
                 (p/then (fn [_]
                           (flush-pending! repo client)))
                 (p/catch (fn [error]
                            (log/error :db-sync/flush-pending-queue-failed
                                       {:repo repo
                                        :error error}))))))
    (flush-pending! repo client)))

(defn- block-ref?
  [v]
  (or (number? v)
      (and (vector? v)
           (= :block/uuid (first v))
           (uuid? (second v)))))

(defn- block-entity
  [db ref]
  (when (block-ref? ref)
    (d/entity db ref)))

(defn- block-entity-ref
  [entity]
  (if-let [block-uuid (:block/uuid entity)]
    [:block/uuid block-uuid]
    (:db/id entity)))

(defn- block-descendants
  [entity]
  (letfn [(collect [block]
            (mapcat (fn [child]
                      (cons child (collect child)))
                    (sort-by :block/order
                             (entity-plus/lookup-kv-then-entity block :block/_raw-parent))))]
    (collect entity)))

(defn- retract-entity-op?
  [item]
  (and (vector? item)
       (contains? #{:db/retractEntity :db.fn/retractEntity} (first item))))

(defn- expand-block-retracts-to-descendants
  [db tx-data]
  (let [roots (into {}
                    (keep (fn [item]
                            (when (retract-entity-op? item)
                              (let [ref (second item)]
                                (when-let [entity (block-entity db ref)]
                                  [ref entity])))))
                    tx-data)
        explicit-retracts (into #{} (map :db/id) (vals roots))
        descendants-by-ref (update-vals roots
                                        #(into [] (remove (comp explicit-retracts :db/id))
                                               (block-descendants %)))
        candidates (into #{} (comp cat (map :db/id)) (vals descendants-by-ref))
        detached (set (delete-blocks/detached-ids db tx-data candidates))]
    (mapcat
     (fn [item]
       (if (retract-entity-op? item)
         (concat (->> (get descendants-by-ref (second item))
                      (filter (comp detached :db/id))
                      (map (fn [entity] [:db/retractEntity (block-entity-ref entity)])))
                 [item])
         [item]))
     tx-data)))

(defn- reverse-history-action!
  [conn local-tx]
  (if-let [tx-data (seq (:reversed-tx local-tx))]
              (let [db @conn
                    tx-data' (cond->> (some->> tx-data
                                              (map (partial resolve-temp-id db))
                                              normalize-tx-data-for-rebase)
                             (= :insert-blocks (:outliner-op local-tx))
                             (expand-block-retracts-to-descendants db))]
      (ldb/transact! conn
                     tx-data'
                     {:outliner-op (:outliner-op local-tx)
                      :reverse? true
                      :skip-validate-db? true}))
    ;; Built-in sync repair :fix rows are idempotent and can be queued without
    ;; reverse data; normal user edits must still carry reverse tx-data.
    (when-not (= :fix (:outliner-op local-tx))
      (invalid-rebase-op! :reverse-history-action
                          {:reason :missing-reversed-tx-data
                           :tx-id (:tx-id local-tx)
                           :outliner-op (:outliner-op local-tx)}))))

(defn- replace-uuid-str-with-eid
  [db v]
  (if (and (string? v) (common-util/uuid-string? v))
    (if-let [entity (d/entity db [:block/uuid (uuid v)])]
      (:db/id entity)
      v)
    v))

(defn- ref-attr?
  [db attr]
  (= :db.type/ref
     (or (get-in (d/schema db) [attr :db/valueType])
         (:db/valueType (d/entity db attr)))))

(defn- resolve-temp-id
  [db datom-v]
  (if (and (= (count datom-v) 5)
           (= (first datom-v) :db/add))
    (let [[op e a v t] datom-v
          e' (replace-uuid-str-with-eid db e)
          v' (if (ref-attr? db a)
               (replace-uuid-str-with-eid db v)
               v)]
      [op e' a v' t])
    datom-v))

(def sync-conflict-attrs
  #{:block/title})

(defn- tx-item-components
  [item]
  (when (and (vector? item) (>= (count item) 4))
    (let [[op e a v] item]
      (when (and (contains? #{:db/add :db/retract} op)
                 (contains? sync-conflict-attrs a))
        {:op op
         :e e
         :a a
         :v v}))))

(defn- tx-entity-uuid
  [db temp-id->uuid e]
  (cond
    (uuid? e) e

    (and (string? e) (common-util/uuid-string? e)) (uuid e)

    (and (vector? e)
         (= :block/uuid (first e))
         (uuid? (second e))) (second e)

    (and (number? e) (contains? temp-id->uuid e)) (get temp-id->uuid e)

    :else (some-> (d/entity db e) :block/uuid)))

(defn- tx-item-created-block-uuid-entry
  [item]
  (let [vector-add? (and (vector? item)
                         (= :db/add (first item)))
        datom-add? (and (not (vector? item))
                        (:added item))]
    (when (or vector-add? datom-add?)
      (let [e (if vector-add? (second item) (:e item))
            a (if vector-add? (nth item 2 nil) (:a item))
            v (if vector-add? (nth item 3 nil) (:v item))]
        (when (and (= :block/uuid a)
                   (or (number? e)
                       (string? e))
                   (uuid? v))
          [e v])))))

(defn- tx-temp-id->uuid
  [tx-data]
  (->> tx-data
       (keep tx-item-created-block-uuid-entry)
       (into {})))

(defn- local-conflict-block-uuids
  [db local-txs]
  (->> local-txs
       (mapcat :tx)
       (keep tx-item-components)
       (keep (fn [{:keys [e]}]
               (tx-entity-uuid db {} e)))
       set))

(defn- remote-sync-conflicts
  [db local-txs remote-txs]
  (let [local-block-uuids (local-conflict-block-uuids db local-txs)]
    (when (seq local-block-uuids)
      (->> remote-txs
           (mapcat (fn [{:keys [tx-data t]}]
                     (let [temp-id->uuid (tx-temp-id->uuid tx-data)]
                       (keep (fn [item]
                               (when-let [{:keys [op e a v]} (tx-item-components item)]
                                 (when (and (= :db/add op) (string? v))
                                   (when-let [block-uuid (tx-entity-uuid db temp-id->uuid e)]
                                     (let [current-value (some-> (d/entity db [:block/uuid block-uuid]) a)]
                                       (when (and (contains? local-block-uuids block-uuid)
                                                  (not= current-value v))
                                         {:block-uuid block-uuid
                                          :attr a
                                          :value v
                                          :remote-t t}))))))
                             tx-data))))
           distinct
           vec))))

(defn- broadcast-sync-conflicts!
  [repo conflicts]
  (doseq [block-uuid (distinct (map :block-uuid conflicts))]
    (shared-service/broadcast-to-clients!
     :sync-conflicts-updated
     {:repo repo
      :block-uuid block-uuid
      :conflicts (client-op/get-sync-conflicts repo block-uuid)})))

(defn- transact-remote-txs!
  [conn remote-txs & {:keys [db-before-local-reversal]}]
  (let [deleted-block-uuid-suffixes (remote-txs-retract-entity-block-uuid-suffixes remote-txs)]
    (loop [remaining remote-txs
           deleted-block-uuid-suffixes deleted-block-uuid-suffixes
           results []]
      (let [db @conn]
        (if-let [remote-tx (first remaining)]
          (let [deleted-block-uuids (first deleted-block-uuid-suffixes)
                tx-data (some->> (:tx-data remote-tx)
                                 (map (partial resolve-temp-id db))
                                 drop-stale-adds-after-remote-entity-delete)
                tx-data (cond->> tx-data
                          (seq deleted-block-uuids)
                          (drop-stale-deleted-block-ref-ops db deleted-block-uuids)

                          (tx-data-has-block-uuid-ref? tx-data)
                          (drop-missing-block-ref-ops db))
                tx-data (cond->> tx-data
                          db-before-local-reversal
                          (drop-local-reversal-stale-target-ops db-before-local-reversal db))
                tx-data (seq (tx-sanitize/sanitize-tx db tx-data))
                tx-meta (apply-tx-meta remote-tx)
                report (ldb/transact! conn tx-data tx-meta)
                results' (cond-> results
                           tx-data
                           (conj {:tx-data tx-data
                                  :report report}))]
            (recur (next remaining)
                   (next deleted-block-uuid-suffixes)
                   results'))
          results)))))

(defn reverse-local-txs!
  [conn local-txs]
  (doall
   (->> local-txs
        reverse
        (map-indexed
         (fn [index local-tx]
           (try
             (reverse-history-action! conn local-tx)
             (catch :default e
               (if (expected-stale-rebase-error? e)
                 (do
                   (log/debug :db-sync/skip-stale-reverse-local-tx
                              {:index index
                               :tx-id (:tx-id local-tx)
                               :outliner-op (:outliner-op local-tx)
                               :error e})
                   {:tx-id (:tx-id local-tx)
                    :status :failed})
                 (do
                   (log/error ::reverse-local-tx-error
                              {:index index
                               :local-tx local-tx
                               :local-txs local-txs})
                   (throw e)))))))
        (keep identity)
        vec)))

(defn- invalid-rebase-op!
  [op data]
  (throw (ex-info "invalid rebase op" (assoc data :op op))))

(defn- expected-stale-rebase-error?
  [error]
  (let [data (ex-data error)]
    (or (= "invalid rebase op" (ex-message error))
        (= :entity-id/missing (:error data))
        (and (= :transact/unique (:error data))
             (= :block/uuid (:attribute data))))))

(defn- history-action-error-reason
  [error]
  (let [message (ex-message error)]
    (if (or (= "invalid rebase op" message)
            (= "Non-transact outliner ops contain numeric entity ids" message))
      :invalid-history-action-ops
      :error)))

(defn- replay-entity-id-value
  [db v]
  (cond
    (number? v)
    v

    (uuid? v)
    (some-> (d/entity db [:block/uuid v]) :db/id)

    (or (vector? v) (qualified-keyword? v))
    (some-> (d/entity db v) :db/id)

    :else
    v))

(defn- replay-entity-id-coll
  [db ids]
  (mapv #(or (replay-entity-id-value db %) %) ids))

(defn- rebase-find-existing-left-sibling
  [current-db target]
  (loop [sibling (ldb/get-left-sibling target)]
    (if (nil? sibling)
      nil
      (if-let [current-sibling (and sibling (d/entity current-db [:block/uuid (:block/uuid sibling)]))]
        current-sibling
        (recur (ldb/get-left-sibling sibling))))))

(defn- rebase-target-ref
  [target-id]
  (cond
    (and (vector? target-id)
         (= :block/uuid (first target-id))
         (uuid? (second target-id)))
    target-id

    (uuid? target-id)
    [:block/uuid target-id]

    (and (map? target-id) (uuid? (:block/uuid target-id)))
    [:block/uuid (:block/uuid target-id)]

    :else
    target-id))

(defn- rebase-resolve-target-and-sibling
  [current-db rebase-db-before target-id sibling?]
  (let [target-ref (rebase-target-ref target-id)
        target (d/entity current-db target-ref)
        target-before (when rebase-db-before
                        (d/entity rebase-db-before target-ref))
        parent-before (when rebase-db-before
                        (:block/parent (d/entity rebase-db-before target-ref)))]
    (cond
      target
      [target sibling?]

      (and target-before parent-before sibling?)
      (if-let [left-sibling (rebase-find-existing-left-sibling current-db target-before)]
        [left-sibling true]
        (when-let [parent (d/entity current-db [:block/uuid (:block/uuid parent-before)])]
          [parent false]))

      :else
      nil)))

(defn- template-parent-ref
  [parent]
  (cond
    (and (vector? parent) (= :block/uuid (first parent)))
    parent

    (uuid? parent)
    [:block/uuid parent]

    (and (map? parent) (uuid? (:block/uuid parent)))
    [:block/uuid (:block/uuid parent)]

    :else
    parent))

(defn- sanitize-template-block
  [current-db rebase-db-before block]
  (let [m (into {} block)
        block-id (:db/id m)
        block-uuid (or (:block/uuid m)
                       (when (number? block-id)
                         (or (some-> rebase-db-before (d/entity block-id) :block/uuid)
                             (some-> (d/entity current-db block-id) :block/uuid)))
                       (when (and (vector? block-id)
                                  (= :block/uuid (first block-id))
                                  (uuid? (second block-id)))
                         (second block-id)))]
    (cond-> (-> m
                (dissoc :db/id :block/order :block/page :block/tx-id)
                (update :block/parent template-parent-ref))
      (uuid? block-uuid)
      (assoc :block/uuid block-uuid))))

(defn- ^:large-vars/cleanup-todo replay-canonical-outliner-op!
  [conn [op args] rebase-db-before]
  (case op
    :save-block
    (let [[block opts] args
          db @conn
          block-uuid (:block/uuid block)
          block-ent (when block-uuid
                      (d/entity db [:block/uuid block-uuid]))
          block-base (dissoc block :db/id :block/order)
          block' (merge block-base
                        (op-construct/rewrite-block-title-with-retracted-refs db block-base))]
      (when (nil? block-ent)
        (invalid-rebase-op! op {:args args
                                :reason :missing-block}))
      (outliner-core/save-block! conn block' opts))

    :insert-blocks
    (let [[blocks target-id opts] args
          db @conn
          [target sibling?] (rebase-resolve-target-and-sibling db rebase-db-before target-id (:sibling? opts))]
      (when-not (and target (seq blocks))
        (invalid-rebase-op! op {:args args}))
      (outliner-core/insert-blocks! conn
                                    (mapv #(op-construct/rewrite-block-title-with-retracted-refs db %) blocks)
                                    target
                                    (assoc opts :sibling? sibling?)))

    :apply-template
    (let [[template-id target-id opts] args
          template-id' (replay-entity-id-value @conn template-id)
          target-id' (replay-entity-id-value @conn target-id)
          [target sibling?] (rebase-resolve-target-and-sibling @conn rebase-db-before target-id' (:sibling? opts))]
      (when-not (and template-id' (d/entity @conn template-id') target)
        (invalid-rebase-op! op {:args args
                                :reason :missing-template-or-target-block}))
      (let [template-uuid (:block/uuid (d/entity @conn template-id'))
            target-uuid (:block/uuid target)]
        (when-not (and (uuid? template-uuid) (uuid? target-uuid))
          (invalid-rebase-op! op {:args args
                                  :reason :missing-template-or-target-uuid}))
        (let [replace-empty-target? (:replace-empty-target? opts)
              template-blocks' (some->> (:template-blocks opts)
                                        (map-indexed
                                         (fn [idx block]
                                           (let [block' (sanitize-template-block @conn rebase-db-before block)
                                                 block'' (if (and replace-empty-target?
                                                                  (zero? idx)
                                                                  (nil? (:block/uuid block')))
                                                           ;; Keep replace-empty-target replay consistent with
                                                           ;; initial apply-template payload where the first
                                                           ;; block uuid is the target uuid.
                                                           (assoc block' :block/uuid target-uuid)
                                                           block')]
                                             (when (:block/uuid block'')
                                               block''))))
                                        (remove nil?)
                                        seq
                                        vec)
              opts' (cond-> (-> opts
                                (assoc :sibling? sibling?)
                                (dissoc :template-blocks))
                      template-blocks'
                      (assoc :template-blocks template-blocks'))]
          (outliner-op/apply-ops!
           conn
           [[:apply-template [template-uuid
                              target-uuid
                              opts']]]
           {:gen-undo-ops? false}))))

    :move-blocks
    (let [[ids target-id opts] args
          ids' (replay-entity-id-coll @conn ids)
          target-id' (replay-entity-id-value @conn target-id)
          blocks (keep #(d/entity @conn %) ids')
          [target sibling?] (rebase-resolve-target-and-sibling @conn rebase-db-before target-id' (:sibling? opts))]
      (when (or (empty? blocks) (nil? target))
        (invalid-rebase-op! op {:args args}))
      (when (seq blocks)
        (outliner-core/move-blocks! conn blocks target (assoc opts :sibling? sibling?))))

    :move-blocks-up-down
    (let [[ids up?] args
          ids' (replay-entity-id-coll @conn ids)
          blocks (keep #(d/entity @conn %) ids')]
      (when (seq blocks)
        (outliner-core/move-blocks-up-down! conn blocks up?)))

    :indent-outdent-blocks
    (let [[ids indent? opts] args
          ids' (replay-entity-id-coll @conn ids)
          blocks (keep #(d/entity @conn %) ids')]
      (when (empty? blocks)
        (invalid-rebase-op! op {:args args}))
      (when (seq blocks)
        (outliner-core/indent-outdent-blocks! conn blocks indent? opts)))

    :delete-blocks
    (let [[ids opts] args
          ids' (replay-entity-id-coll @conn ids)
          blocks (keep #(d/entity @conn %) ids')]
      ;; Keep delete replay idempotent under concurrent edits where blocks may already
      ;; be gone, but still leave a debug breadcrumb for malformed/missing targets.
      (when (empty? blocks)
        (log/debug :db-sync/drop-delete-blocks-replay
                   {:args args}))
      (when (seq blocks)
        (outliner-core/delete-blocks! conn blocks opts)))

    :create-page
    (let [[title opts] args
          page-uuid (:uuid opts)
          existing-page (or (when (uuid? page-uuid)
                              (d/entity @conn [:block/uuid page-uuid]))
                            ;; A page, a tag or a property can share a title;
                            ;; only an entity of the kind being created is
                            ;; this page.
                            (let [page (ldb/get-page @conn title)]
                              (when (and (not (ldb/property? page))
                                         (= (boolean (:class? opts)) (boolean (ldb/class? page))))
                                page)))]
      (cond
        (and existing-page
             (not (ldb/recycled? existing-page)))
        [(:block/title existing-page) (:block/uuid existing-page)]

        (and (uuid? page-uuid)
             (ldb/recycled? existing-page))
        (let [recycled-ancestors (loop [e (:logseq.property.recycle/original-parent existing-page)
                                        acc ()]
                                   (if (and e (ldb/recycled? e))
                                     (recur (:logseq.property.recycle/original-parent e)
                                            (conj acc e))
                                     acc))]
          ;; restore top-down so each page's original parent is already live;
          ;; re-read entities per step so prior restores are visible
          (doseq [ancestor (concat recycled-ancestors [existing-page])]
            (let [fresh (d/entity @conn (:db/id ancestor))]
              (ldb/transact! conn
                             (outliner-recycle/restore-tx-data @conn fresh)
                             {:outliner-op :create-page}))))

        :else
        (outliner-page/create! conn title opts)))

    :delete-page
    (let [[page-uuid opts] args]
      (outliner-page/delete! conn page-uuid opts))

    :upsert-property
    (apply outliner-property/upsert-property! conn args)

    :restore-recycled
    (let [[root-id] args
          root-ref (cond
                     (and (vector? root-id)
                          (= :block/uuid (first root-id)))
                     root-id

                     (uuid? root-id)
                     [:block/uuid root-id]

                     :else
                     root-id)
          root (d/entity @conn root-ref)
          tx-data (when root
                    (seq (outliner-recycle/restore-tx-data @conn root)))]
      (when-not tx-data
        (invalid-rebase-op! op {:args args
                                :reason :invalid-restore-target}))
      (ldb/transact! conn tx-data
                     {:outliner-op :restore-recycled}))

    :recycle-delete-permanently
    (let [[root-id] args
          root-ref (cond
                     (and (vector? root-id)
                          (= :block/uuid (first root-id)))
                     root-id

                     (uuid? root-id)
                     [:block/uuid root-id]

                     :else
                     root-id)
          root (d/entity @conn root-ref)
          tx-data (when root
                    (seq (outliner-recycle/permanently-delete-tx-data @conn root)))]
      ;; Keep replay idempotent under concurrent edits where the recycled root may
      ;; already be permanently removed by a preceding remote tx.
      (when (seq tx-data)
        (ldb/transact! conn tx-data
                       {:outliner-op :recycle-delete-permanently})))

    (let [[tx-data tx-meta] args
          tx-data (expand-block-retracts-to-descendants @conn tx-data)]
      (when-let [tx-data (seq tx-data)]
        (ldb/transact! conn tx-data tx-meta)))))

(defn- reapply-order-repair!
  [conn tx-data]
  (let [db @conn
        order-datoms (keep (fn [[op entity attr]]
                             (when (and (= :db/add op) (= :block/order attr))
                               (when-let [eid (d/entid db entity)]
                                 (first (d/datoms db :eavt eid :block/order)))))
                           tx-data)]
    (sync-order/fix-duplicate-orders! conn order-datoms {:gen-undo-ops? false})))

(defn- restore-rebased-block-metadata!
  [conn db-before-replay tx-data]
  (let [db @conn
        temp-id->uuid (tx-temp-id->uuid tx-data)
        metadata
        (keep (fn [[op block attr value]]
                (when (and (= :db/add op)
                           (contains? #{:block/created-at :logseq.property/created-by-ref} attr))
                  (when-let [block-uuid (get temp-id->uuid block)]
                    (let [ref [:block/uuid block-uuid]
                          prior (d/entity db-before-replay ref)]
                      (when (d/entity db ref)
                        (if (= attr :block/created-at)
                          ;; A lost ACK can cause a second insert of a live block.
                          ;; Keep its server timestamp, or the original offline time for a new block.
                          (when-let [created (if prior (:block/created-at prior) value)]
                            [:db/add ref attr created])
                          (when-not prior
                            (when-let [creator (tx-entity-uuid db temp-id->uuid value)]
                              (let [creator-ref [:block/uuid creator]]
                                (when (d/entity db creator-ref)
                                  [:db/add ref attr creator-ref]))))))))))
              tx-data)]
    (when (seq metadata)
      (ldb/transact! conn metadata))))

(defn- skip-existing-journal-template-defaults
  [db tx-data]
  ;; Both devices seed the same deterministic UUIDs. Only a creation asserts
  ;; the UUID; subsequent edits address the block through a lookup ref.
  (let [existing (into #{}
                       (keep (fn [[temp-id block-uuid]]
                               (when (and (string/starts-with? (str block-uuid) "00000005-")
                                          (d/entid db [:block/uuid block-uuid]))
                                 temp-id)))
                       (tx-temp-id->uuid tx-data))]
    (if (seq existing)
      ;; Keep identity assertions so other new blocks can still refer to them.
      (remove (fn [[op e a]]
                (and (= :db/add op) (contains? existing e) (not= :block/uuid a)))
              tx-data)
      tx-data)))

(defn- block-delete-state
  [db eid]
  ;; Reversal can allocate different entity IDs and regenerate timestamps
  ;; and order keys. Compare stable content, placement and property values.
  (let [identity-of (fn [id]
                      (let [target (d/entity db id)]
                        (or (:block/uuid target) (:db/ident target) id)))
        entity (d/entity db eid)
        content (into #{}
                      (keep (fn [{:keys [a v]}]
                              (when-not (contains? #{:block/tx-id :block/updated-at :block/created-at
                                                     :block/order :block/refs :block/page} a)
                                [a (if (ref-attr? db a) (identity-of v) v)])))
                      (d/datoms db :eavt eid))]
    ;; A new link can keep a value alive without changing the value itself.
    (if (:logseq.property/created-from-property entity)
      (into content (map (fn [{:keys [e a]}] [:incoming a (identity-of e)]))
            (outliner-property/value-block-references db entity))
      content)))

(defn- delete-snapshots
  [local-txs reversals]
  ;; Undoing each delete restores the tree as seen at that step, including
  ;; earlier offline edits. Keep only the restored rows, not every database.
  (into {}
        (keep (fn [[tx {:keys [db-after tx-data]}]]
                ;; Clearing a property can retract its value block through a
                ;; raw transaction. Its reversal restores the value's owner
                ;; attribute even when there is no semantic delete operation.
                (let [restored (for [{:keys [e a v added]} tx-data
                                     :when (and added (= :block/uuid a))]
                                 [e v])]
                  (when (or (some #(= :delete-blocks (first %)) (:forward-outliner-ops tx))
                            (some (fn [[e]] (:logseq.property/created-from-property (d/entity db-after e)))
                                  restored))
                    [(:tx-id tx)
                     (into {} (for [[e uuid] restored]
                                [uuid (block-delete-state db-after e)]))]))))
        (map vector (reverse local-txs) reversals)))

(defn- check-replayed-deletes!
  [original current datoms]
  ;; Inspect the actual cascade before committing the temporary transaction.
  ;; A child that moved away or was promoted by a merge is not retracted.
  (doseq [{:keys [a v added]} datoms
          :when (and (= :block/uuid a) (not added))
          :let [eid (d/entid current [:block/uuid v])]
          :when (and eid (not= (get original v) (block-delete-state current eid)))]
    (invalid-rebase-op! :delete-blocks {:reason :remote-change :block/uuid v})))

(defn- missing-restore-blocks
  [db [op [blocks] :as entry]]
  ;; An undo can follow a blocked delete, or only part of the original tree
  ;; may have been removed. Never reinsert a live block from an old snapshot.
  (if (= op :insert-blocks)
    (let [missing (filterv #(not (d/entid db [:block/uuid (:block/uuid %)])) blocks)]
      (when (seq missing)
        (assoc-in entry [1 0] missing)))
    entry))

(defn- rebase-local-op!
  [delete-bases conn local-tx rebase-db-before]
  ;; Built-in schema repairs are queued for upload without changing the DB.
  (if (and (= :fix (:outliner-op local-tx))
           (empty? (:reversed-tx local-tx)))
    {:tx-id (:tx-id local-tx)
     :status :kept}
    (let [order-repair? (= :fix (:outliner-op local-tx))
          {:keys [forward-ops inverse-ops]} (when-not order-repair?
                                            (rebase-history-ops local-tx rebase-db-before))
          tx-meta (cond-> {:outliner-op :rebase
                           :original-outliner-op (:outliner-op local-tx)
                           :db-sync/rebased-local? true
                           ;; A second pull can arrive before the rebased queue uploads.
                           :db-sync/undo-redo (:db-sync/undo-redo local-tx)
                           ;; Keep stable tx-id across rebases so one logical pending op
                           ;; doesn't fan out into duplicated pending rows.
                           :db-sync/tx-id (:tx-id local-tx)
                           :db-sync/forward-outliner-ops forward-ops
                           :db-sync/inverse-outliner-ops inverse-ops}
                    ;; Replayed recorded tx-data already contains the transact
                    ;; pipeline's effects for the original tx.
                    (not (seq forward-ops))
                    (assoc :db-sync/replayed-tx-data? true))
          forward-ops' (when-not order-repair?
                         (or forward-ops
                             (let [tx-data (->> (:tx local-tx)
                                                (skip-existing-journal-template-defaults @conn)
                                                normalize-tx-data-for-rebase)]
                               [[:transact [tx-data (assoc tx-meta :db-sync/suppress-stale-rebase-transact-failed-log? true)]]])))]
      (try
        (let [rebase-tx-report
              (ldb/batch-transact-with-temp-conn!
               conn
               tx-meta
               (fn [conn *datoms]
                 ;; Remote edits can move a repaired block or resolve the
                 ;; collision. Recheck its current siblings before repairing.
                 (if order-repair?
                   (reapply-order-repair! conn (:tx local-tx))
                   (let [db-before-replay @conn]
                     (doseq [op (if (and (= :undo (:db-sync/undo-redo local-tx))
                                         (some #(= :delete-blocks (first %)) inverse-ops))
                                  (keep (partial missing-restore-blocks db-before-replay) forward-ops')
                                  forward-ops')]
                       (replay-canonical-outliner-op! conn op rebase-db-before))
                     (when-let [original (get delete-bases (:tx-id local-tx))]
                       (check-replayed-deletes! original db-before-replay @*datoms))
                     (when (seq forward-ops)
                       (restore-rebased-block-metadata! conn db-before-replay (:tx local-tx)))
                     (when-let [fixups (seq (tx-sanitize/derive-block-page-fixups @conn @*datoms))]
                       (ldb/transact! conn fixups {:db-sync/replayed-tx-data? true}))))))
              status (if rebase-tx-report :rebased :no-op)]
          {:tx-id (:tx-id local-tx)
           :status status})
        (catch :default error
          (let [drop-log {:tx-id (:tx-id local-tx)
                          :outliner-op (:outliner-op local-tx)
                          :undo? (:undo? local-tx)
                          :redo? (:redo? local-tx)
                          :error error}]
            (when-not (expected-stale-rebase-error? error)
              (log/warn :db-sync/drop-op-driven-pending-tx drop-log))
            {:tx-id (:tx-id local-tx)
             :status :failed}))))))

(defn- rebase-local-txs!
  [delete-bases conn local-txs rebase-db-before]
  (mapv (fn [local-tx]
          (rebase-local-op! delete-bases conn local-tx rebase-db-before))
        local-txs))

(defn- fix-tx!
  [conn rebase-tx-report tx-meta]
  (sync-order/fix-duplicate-orders! conn
                                    (:tx-data rebase-tx-report)
                                    tx-meta))

(defn- sync-fix-tx-meta
  []
  {:outliner-op :fix
   :gen-undo-ops? false
   :db-sync/tx-id (random-uuid)})

(defn- repair-applied-txs!
  [conn tx-report]
  (when (seq (:tx-data tx-report))
    (fix-tx! conn tx-report (sync-fix-tx-meta))))

(defn- pending-tx-ids
  [local-txs]
  (mapv :tx-id local-txs))

(defn- pending-tx-snapshot-changed?
  [repo local-txs]
  (not= (pending-tx-ids local-txs)
        (pending-tx-ids (pending-txs repo))))

(defn- fail-if-pending-tx-snapshot-changed!
  [repo local-txs]
  (when (pending-tx-snapshot-changed? repo local-txs)
    (throw (ex-info "pending local tx snapshot changed during remote apply"
                    {:code :pending-tx-snapshot-changed
                     :repo repo
                           :local-tx-ids (pending-tx-ids local-txs)
                           :current-local-tx-ids (pending-tx-ids (pending-txs repo))}))))

(defn- remote-batch-tx-meta
  [db-migrate?]
  (cond-> {:rtc-tx? true}
    db-migrate?
    ;; Keep the migration datoms as received, but stamp block revisions for
    ;; the whole committed pull so that active clients receive its changes.
    (assoc :db-migrate? true
           :outliner-op :db-migrate
           :transact-remote? true)))

(defn- apply-remote-tx-with-local-changes!
  [{:keys [repo conn local-txs remote-txs db-migrate?]}]
  (let [tx-meta (assoc (remote-batch-tx-meta db-migrate?) :with-local-changes? true)
        *rebase-tx-reports (atom [])
        *rebase-results (atom [])
        *remote-tx-results (atom [])
        rebase-db-before @conn
        conflicts (remote-sync-conflicts rebase-db-before local-txs remote-txs)]
    (try
      (when (seq conflicts)
        (client-op/add-sync-conflicts! repo conflicts)
        (broadcast-sync-conflicts! repo conflicts))
      (let [tx-report (ldb/batch-transact-with-temp-conn!
                       conn
                       tx-meta
                       (fn [conn]
                         (let [delete-bases (delete-snapshots local-txs (reverse-local-txs! conn local-txs))]
                           (reset! *remote-tx-results
                                   (transact-remote-txs! conn remote-txs
                                                         :db-before-local-reversal rebase-db-before))
                           (reset! *rebase-results
                                   (rebase-local-txs! delete-bases conn local-txs rebase-db-before))))

                       {:listen-db (fn [{:keys [tx-meta tx-data] :as tx-report}]
                                     (when (and (= :rebase (:outliner-op tx-meta))
                                                (:db-sync/rebased-local? tx-meta)
                                                (seq tx-data))
                                       (swap! *rebase-tx-reports conj tx-report)))
                        :before-commit #(fail-if-pending-tx-snapshot-changed! repo local-txs)})]
        (doseq [tx-report @*rebase-tx-reports]
          (handle-local-tx! repo tx-report))

        (repair-applied-txs! conn tx-report)
        (finish-rebased-txs! repo @*rebase-results)
        {:remote-asset-tx-data (mapcat (comp :tx-data :report) @*remote-tx-results)})

      (catch :default e
        (js/console.error e)
        (throw e))
      (finally
        (reset! *rebase-tx-reports nil)
        (reset! *rebase-results nil)
        (worker-undo-redo/clear-history! repo)))))

(defn- apply-remote-tx-without-local-changes!
  [{:keys [repo conn local-txs remote-txs db-migrate?]}]
  (let [remote-tx-results (atom [])
        tx-report (ldb/batch-transact-with-temp-conn!
                   conn
                   (assoc (remote-batch-tx-meta db-migrate?) :without-local-changes? true)
                   (fn [conn]
                     (reset! remote-tx-results
                             (transact-remote-txs! conn remote-txs)))
                   {:before-commit #(fail-if-pending-tx-snapshot-changed! repo local-txs)})]
    (repair-applied-txs! conn tx-report)
    {:remote-asset-tx-data (mapcat (comp :tx-data :report) @remote-tx-results)}))

(defn- report-apply-remote-txs-error!
  [error {:keys [has-local-changes? remote-txs local-txs]}]
  (try
    (platform/post-message!
     (platform/current)
     :capture-error
     (cond-> {:error (js/Error. "Sync apply remote txs failed")
              :payload {:source "db-sync"
                        :operation "apply-remote-txs"
                        :has-local-changes has-local-changes?
                        :remote-tx-count (count remote-txs)
                        :local-tx-count (count local-txs)}}
       (ex-data error)
       (assoc :extra {:error-data (str (ex-data error))})))
    (catch :default report-error
      (log/error :db-sync/report-apply-remote-txs-error-failed
                 {:error report-error}))))

(defn- eager-remote-asset-download-owner?
  []
  (contains? #{:cli :electron}
             (try
               (platform/env-flag (platform/current) :owner-source)
               (catch :default _
                 nil))))

(defn- download-missing-remote-assets-for-owner!
  [repo client remote-tx-data]
  (when (and (:graph-id client)
             (eager-remote-asset-download-owner?))
    (let [candidates (some-> (worker-state/get-datascript-conn repo)
                             deref
                             (sync-assets/remote-asset-download-candidates-in-tx remote-tx-data))]
      (when (seq candidates)
        (p/let [graph-id (:graph-id client)
                {:keys [failed]} (sync-assets/download-remote-assets-if-missing! repo graph-id candidates)]
          (when (and (pos? failed) (sync-auth/asset-paused? graph-id))
            (client-op/mark-journal-download-pending! repo graph-id "assets")))))))

(defn- <retry-journal-download! [repo graph-id kind]
  (case kind
    "titles" (p/let [_ (rehydrate-large-titles! repo {:graph-id graph-id})]
               true)
    "assets" (p/let [result (sync-assets/download-missing-remote-assets! repo graph-id)]
               (zero? (:failed result)))))

(defn resume-journal-downloads! [repo {:keys [graph-id] :as client}]
  (let [conn (worker-state/get-datascript-conn repo)
        current? #(and (identical? conn (worker-state/get-datascript-conn repo))
                       (identical? client (current-client repo)))]
    (when (and conn graph-id (not (sync-auth/asset-paused? graph-id)))
      (doseq [kind (cond-> ["titles"] (eager-remote-asset-download-owner?) (conj "assets"))
              :let [marker (client-op/pending-journal-download repo graph-id kind)]
              :when marker]
        (sync-assets/enqueue-asset-task!
         client
         (fn []
           (when (and (current?) (not (sync-auth/asset-paused? graph-id)))
             (-> (p/let [complete? (<retry-journal-download! repo graph-id kind)]
                   (when (and complete? (current?))
                     (client-op/clear-journal-download! repo graph-id kind marker)))
                 (p/catch (fn [error]
                            (when-not (sync-auth/asset-paused? graph-id)
                              (log/warn :db-sync/journal-download-failed {:repo repo :error error}))))))))))))

(defn- finish-apply-remote-txs!
  [repo client remote-tx-data remote-asset-tx-data]
  (when-let [*inflight (:inflight client)]
    (reset! *inflight []))

  (p/let [_ (when-let [result (rehydrate-large-titles! repo {:tx-data remote-tx-data
                                                             :graph-id (:graph-id client)})]
              (p/catch result
                       (fn [error]
                         (if (#{401 403} (:status (ex-data error)))
                           (client-op/mark-journal-download-pending! repo (:graph-id client) "titles")
                           (log/error :db-sync/large-title-rehydrate-failed
                                      {:repo repo :error error})))))
          _ (download-missing-remote-assets-for-owner! repo client remote-asset-tx-data)]
    nil))

(defn- <retry-apply-remote-txs!
  [repo client remote-txs snapshot-retry-count]
  (p/then (p/resolved nil)
          (fn [_]
            (apply-remote-txs! repo client remote-txs snapshot-retry-count))))

(defn- apply-remote-txs-with-retry!
  [{:keys [repo client has-local-changes? remote-txs local-txs apply-context remote-tx-data
           snapshot-retry-count]}]
  (let [apply-result (try
                       (if has-local-changes?
                         (apply-remote-tx-with-local-changes! apply-context)
                         (apply-remote-tx-without-local-changes! apply-context))
                       (catch :default error
                         (if (or (= :pending-tx-snapshot-changed (:code (ex-data error)))
                                 (pending-tx-snapshot-changed? repo local-txs))
                           (let [retry-payload {:repo repo
                                                :snapshot-retry-count snapshot-retry-count
                                                :remote-tx-count (count remote-txs)
                                                :local-tx-ids (pending-tx-ids local-txs)
                                                :current-local-tx-ids (pending-tx-ids (pending-txs repo))
                                                :error error}]
                             (if (< snapshot-retry-count max-remote-apply-snapshot-retries)
                               (do
                                 (log/warn :db-sync/retry-remote-apply-after-local-tx-snapshot-drift
                                           retry-payload)
                                 {::retry-result
                                  (<retry-apply-remote-txs! repo client remote-txs (inc snapshot-retry-count))})
                               (do
                                 (log/warn :db-sync/delay-remote-apply-after-local-tx-snapshot-drift
                                           retry-payload)
                                 {::retry-result
                                  (p/then (p/delay remote-apply-snapshot-retry-delay-ms)
                                          (fn [_]
                                            (apply-remote-txs! repo client remote-txs 0)))})))
                           (do
                             (log/error :db-sync/apply-remote-txs-failed
                                        {:repo repo
                                         :has-local-changes? has-local-changes?
                                         :remote-tx-count (count remote-txs)
                                         :local-tx-count (count local-txs)
                                         :remote-txs remote-txs
                                         :local-txs local-txs
                                         :error error})
                             (report-apply-remote-txs-error!
                              error
                              {:has-local-changes? has-local-changes?
                               :remote-txs remote-txs
                               :local-txs local-txs})
                             (throw error)))))]
    (if (contains? apply-result ::retry-result)
      (::retry-result apply-result)
      (finish-apply-remote-txs! repo client remote-tx-data (:remote-asset-tx-data apply-result)))))

(defn apply-remote-txs!
  ([repo client remote-txs]
   (apply-remote-txs! repo client remote-txs 0))
  ([repo client remote-txs snapshot-retry-count]
   (if-let [conn (worker-state/get-datascript-conn repo)]
     (let [local-txs (pending-txs repo)
           has-local-changes? (boolean (seq local-txs))
           remote-tx-data* (mapcat :tx-data remote-txs)
           db-migrate? (remote-txs-db-migrate? remote-txs)
           apply-context {:repo repo
                          :conn conn
                          :local-txs local-txs
                          :remote-txs remote-txs
                          :temp-tx-meta {:rtc-tx? true
                                         :gen-undo-ops? false}
                          :db-migrate? db-migrate?}
           apply-args {:repo repo
                       :client client
                       :has-local-changes? has-local-changes?
                       :remote-txs remote-txs
                       :local-txs local-txs
                       :apply-context apply-context
                       :remote-tx-data remote-tx-data*
                       :snapshot-retry-count snapshot-retry-count}]
       (apply-remote-txs-with-retry! apply-args))
     (fail-fast :db-sync/missing-db {:repo repo :op :apply-remote-txs}))))

(defn apply-remote-tx!
  [repo client tx-data]
  (apply-remote-txs! repo client [{:tx-data tx-data}]))

(defn- enqueue-local-tx-aux
  [repo {:keys [tx-data db-after db-before] :as tx-report}]
  (let [normalized (normalize-tx-data db-after db-before tx-data)
        reversed-datoms (reverse-tx-data db-before db-after tx-data)]
    ;; (prn :debug :reversed-datoms reversed-datoms)
    ;; (prn :debug :enqueue-local-tx :tx-data)
    ;; (cljs.pprint/pprint tx-data)
    ;; (prn :debug :enqueue-local-tx :normalized)
    ;; (cljs.pprint/pprint normalized)

    (when (seq normalized)
      (persist-local-tx! repo tx-report normalized reversed-datoms)
      (when-let [client @worker-state/*db-sync-client]
        (when (= repo (:repo client))
          (enqueue-flush-pending! repo client))))))

(defn- persistable-local-tx-meta?
  [tx-meta]
  (and (not (:rtc-tx? tx-meta))
       (not (:transact-remote? tx-meta))
       (not (:sync-download-graph? tx-meta))
       (:persist-op? tx-meta true)
       (or (not= :rebase (:outliner-op tx-meta))
           (:db-sync/rebased-local? tx-meta))))

(defn enqueue-local-tx!
  [repo {:keys [tx-meta tx-data] :as tx-report}]
  (when (worker-state/get-datascript-conn repo)
    (when (and (persistable-local-tx-meta? tx-meta)
               (not (and (:batch-tx-report? tx-meta) (not= :rebase (:outliner-op tx-meta))))
               (not (:reverse? tx-meta))
               (seq tx-data))
      (enqueue-local-tx-aux repo tx-report))))

(defn handle-local-tx!
  [repo {:keys [tx-data tx-meta db-after] :as tx-report}]
  (when (and (seq tx-data)
             (persistable-local-tx-meta? tx-meta))
    (enqueue-local-tx! repo tx-report)
    (asset-db-listener/generate-asset-ops repo tx-report)
    (when-let [client @worker-state/*db-sync-client]
      (when (and (= repo (:repo client))
                 (:kv/value (d/entity db-after :logseq.kv/graph-remote?)))
        (sync-assets/enqueue-asset-sync!
         repo client
         {:enqueue-asset-task-f sync-assets/enqueue-asset-task!
          :current-client-f current-client
          :broadcast-rtc-state!-f broadcast-rtc-state!
          :fail-fast-f fail-fast})))))
