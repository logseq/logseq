(ns frontend.worker.sync.download
  "Download helpers for graph snapshots."
  (:require
   [datascript.core :as d]
   [frontend.common.thread-api :as thread-api]
   [frontend.worker-common.util :as worker-util]
   [frontend.worker.platform :as platform]
   [frontend.worker.search :as search]
   [frontend.worker.shared-service :as shared-service]
   [frontend.worker.state :as worker-state]
   [frontend.worker.sync.auth :as sync-auth]
   [frontend.worker.sync.client-op :as client-op]
   [frontend.worker.sync.crypt :as sync-crypt]
   [frontend.worker.sync.log-and-state :as rtc-log-and-state]
   [frontend.worker.sync.temp-sqlite :as sync-temp-sqlite]
   [frontend.worker.sync.util :refer [fail-fast] :as sync-util]
   [lambdaisland.glogi :as log]
   [logseq.db-sync.snapshot :as snapshot]
   [logseq.db.common.sqlite :as common-sqlite]
   [logseq.db.frontend.schema :as db-schema]
   [promesa.core :as p]
   [logseq.db :as ldb]))

(defn- ->uint8 [data]
  (cond
    (instance? js/Uint8Array data) data
    (instance? js/ArrayBuffer data) (js/Uint8Array. data)
    (string? data) (.encode (js/TextEncoder.) data)
    :else (js/Uint8Array. data)))

(defn- gzip-bytes?
  [^js payload]
  (and (some? payload)
       (>= (.-byteLength payload) 2)
       (= 31 (aget payload 0))
       (= 139 (aget payload 1))))

(defn- bytes->stream
  [^js payload]
  (js/ReadableStream.
   #js {:start (fn [controller]
                 (.enqueue controller payload)
                 (.close controller))}))

(defn- <decompress-gzip-bytes
  [^js payload]
  (if (exists? js/DecompressionStream)
    (p/let [stream (bytes->stream payload)
            decompressed (.pipeThrough stream (js/DecompressionStream. "gzip"))
            resp (js/Response. decompressed)
            buf (.arrayBuffer resp)]
      (->uint8 buf))
    (p/rejected (ex-info "gzip decompression not supported"
                         {:type :db-sync/decompression-not-supported}))))

(defn- <snapshot-response-bytes
  [^js resp]
  (p/let [buf (.arrayBuffer resp)
          chunk (->uint8 buf)]
    (if (gzip-bytes? chunk)
      (<decompress-gzip-bytes chunk)
      chunk)))

(defn- <stream-starts-with-gzip?
  [^js stream]
  (let [reader (.getReader stream)]
    (-> (p/loop [first-byte nil]
          (p/let [result (.read reader)]
            (if (.-done result)
              false
              (let [payload (->uint8 (.-value result))
                    len (.-byteLength payload)]
                (cond
                  (zero? len)
                  (p/recur first-byte)

                  (some? first-byte)
                  (and (= 31 first-byte) (= 139 (aget payload 0)))

                  (>= len 2)
                  (gzip-bytes? payload)

                  :else
                  (p/recur (aget payload 0)))))))
        (p/catch (fn [_] false))
        (p/finally (fn []
                     (try
                       (.releaseLock reader)
                       (catch :default _))
                     (try
                       (when (fn? (.-cancel stream))
                         (-> (.cancel stream)
                             (p/catch (fn [_] nil))))
                       (catch :default _))
                     nil)))))

(defn- <response-body-stream
  [^js resp]
  (let [body (.-body resp)
        encoding (some-> resp .-headers (.get "content-encoding"))]
    (cond
      (nil? body)
      (p/resolved nil)

      ;; Never trust `content-encoding`, in either direction.
      ;; Some runtimes (e.g. Node/undici fetch) may auto-decompress body while
      ;; still exposing `content-encoding: gzip` in headers.
      ;; A proxy that drops gzip from the request's `Accept-Encoding`, or strips
      ;; the response header, leaves the snapshot gzip-compressed with no
      ;; `content-encoding` at all.
      ;; We stream-decompress whenever the first bytes are actual gzip magic.
      ;; A frame starts with its 4-byte length, so a frame can only look like
      ;; gzip if it is over 529MB.
      (and (exists? js/DecompressionStream)
           (fn? (.-tee body)))
      (let [branches (.tee body)
            probe (aget branches 0)
            payload (aget branches 1)]
        (-> (<stream-starts-with-gzip? probe)
            (p/then (fn [gzip?]
                      (if gzip?
                        (.pipeThrough payload (js/DecompressionStream. "gzip"))
                        payload)))
            ;; If probing fails, keep original payload stream.
            (p/catch (fn [_] payload))))

      ;; If we cannot safely probe (no tee support), do not guess.
      ;; Fall back to the arrayBuffer path where we inspect magic bytes first.
      (= "gzip" encoding)
      (p/resolved nil)

      :else
      (p/resolved body))))

(defn- <flush-row-batches!
  [rows batch-size on-batch]
  (p/loop [remaining rows]
    (if (>= (count remaining) batch-size)
      (let [batch (subvec remaining 0 batch-size)
            rest-rows (subvec remaining batch-size)]
        (p/let [_ (on-batch batch)]
          (p/recur rest-rows)))
      remaining)))

(defn- <stream-snapshot-row-batches!
  [^js resp batch-size on-batch]
  (p/let [stream (<response-body-stream resp)]
    (if stream
      (let [reader (.getReader stream)]
        (p/loop [buffer nil
                 pending []]
          (p/let [result (.read reader)]
            (if (.-done result)
              (let [pending (if (and buffer (pos? (.-byteLength buffer)))
                              (into pending (snapshot/finalize-framed-buffer buffer))
                              pending)]
                (if (seq pending)
                  (p/let [_ (on-batch pending)]
                    {:chunk-count 1})
                  {:chunk-count 0}))
              (let [{rows :rows next-buffer :buffer} (snapshot/parse-framed-chunk buffer (->uint8 (.-value result)))
                    pending (into pending rows)]
                (p/let [pending (<flush-row-batches! pending batch-size on-batch)]
                  (p/recur next-buffer pending)))))))
      (p/let [snapshot-bytes (<snapshot-response-bytes resp)
              rows (vec (snapshot/finalize-framed-buffer snapshot-bytes))]
        (if (seq rows)
          (p/let [_ (on-batch rows)]
            {:chunk-count 1})
          {:chunk-count 0})))))

(defn- with-auth-headers
  [opts]
  (sync-auth/with-auth-headers
   #(sync-auth/auth-headers (worker-state/get-id-token))
   opts))

(defn- fetch-json
  [url opts schema]
  (sync-util/fetch-json url opts {:response-schema schema}))

(defn- snapshot-stream-request-url
  "Request the snapshot from the sync server the client already reached.

  Self-hosted nodes build `:url` from the request they see. Behind TLS, or when
  `DB_SYNC_BASE_URL` points at another host, that absolute URL is a different
  origin. The desktop app is a secure context, so the follow-up fetch fails
  with \"Failed to fetch\" while metadata and key requests to `base` succeed.
  An external object URL, such as a presigned snapshot, is fetched unchanged."
  [base graph-id server-url]
  (let [stream-path (str "/sync/" graph-id "/snapshot/stream")
        parsed (when (string? server-url)
                 (try (js/URL. server-url)
                      (catch :default _ nil)))]
    (if (and parsed (= stream-path (.-pathname parsed)))
      (str base stream-path (.-search parsed))
      (or server-url (str base stream-path)))))

(defonce ^:private *import-state (atom nil))
(def ^:private snapshot-import-datoms-batch-size 10000)

(defn complete-datoms-import!
  [repo graph-id remote-tx]
  (-> (p/do!
       (when-let [search-db (worker-state/get-sqlite-conn repo :search)]
         (search/truncate-table! search-db))
       (->
        (if-let [rehydrate-f (@thread-api/*thread-apis :thread-api/db-sync-rehydrate-large-titles)]
          (rehydrate-f repo graph-id)
          (fail-fast :db-sync/missing-field {:field :thread-api/db-sync-rehydrate-large-titles}))
        (p/catch (fn [error]
                   (log/error ::rehydrate-large-title-failed error))))
       (when-let [^js db (worker-state/get-sqlite-conn repo :db)]
         (.exec db "PRAGMA wal_checkpoint(TRUNCATE)"))
       (client-op/update-local-tx repo remote-tx)
       (shared-service/broadcast-to-clients! :add-repo {:repo repo}))
      (p/catch (fn [error]
                 (js/console.error error)))))

(defn- require-thread-api-f!
  [k]
  (if-let [f (@thread-api/*thread-apis k)]
    f
    (fail-fast :db-sync/missing-field {:field k})))

(defn- stale-import-ex-info
  [repo graph-id import-id]
  (ex-info "stale db sync import"
           {:type :db-sync/stale-import
            :repo repo
            :graph-id graph-id
            :import-id import-id}))

(defn- import-temp-pool-name
  [repo]
  (worker-util/get-pool-name (str "download-import-" repo)))

(defn- close-import-state!
  [{:keys [rows-db rows-pool rows-opening]}]
  (if rows-opening
    (.then rows-opening close-import-state! (constantly nil))
    (do
      (when rows-db
        (try
          (.close rows-db)
          (catch :default error
            (log/error :db-sync/close-import-db-failed error))))
      (when rows-pool
        (-> (platform/remove-storage-pool! (platform/current) rows-pool)
            (p/catch (fn [error]
                       (log/error :db-sync/remove-import-pool-failed error))))))))

(defn close-import-state-for-repo!
  [repo]
  (when-let [state @*import-state]
    (when (= repo (:repo state))
      (reset! *import-state nil)
      (close-import-state! state))))

(defn- clear-import-state!
  [import-id]
  (when-let [state @*import-state]
    (when (= import-id (:import-id state))
      (reset! *import-state nil)
      (close-import-state! state))))

(defn- require-import-state!
  [repo graph-id import-id]
  (let [state @*import-state]
    (when-not (and state
                   (= import-id (:import-id state))
                   (or (nil? repo) (= repo (:repo state)))
                   (= graph-id (:graph-id state)))
      (throw (stale-import-ex-info repo graph-id import-id)))
    state))

(defn- upsert-addr-content!
  [^js db data]
  (.transaction
   db
   (fn [tx]
     (doseq [item data]
       (.exec tx #js {:sql "INSERT INTO kvs (addr, content, addresses) values ($addr, $content, $addresses) on conflict(addr) do update set content = $content, addresses = $addresses"
                      :bind item})))))

(defn import-rows-batch!
  [{:keys [rows-db]} rows]
  (when-not rows-db
    (throw (ex-info "missing import rows db"
                    {:type :db-sync/missing-field
                     :field :rows-db})))
  (let [data (map (fn [[addr content addresses]]
                    #js {:$addr addr
                         :$content content
                         :$addresses addresses})
                  rows)]
    (upsert-addr-content! rows-db data))
  (count rows))

(defn- <create-import-temp-db!
  [repo]
  (p/let [{:keys [db pool]} (sync-temp-sqlite/<create-temp-sqlite-db!
                            (import-temp-pool-name repo) "/download-import.sqlite")]
    {:rows-db db :rows-pool pool}))

(defn- <ensure-import-rows-db!
  [{:keys [import-id repo graph-id rows-db rows-opening] :as state}]
  (if rows-db
    (p/resolved state)
    (let [opening (or rows-opening (<create-import-temp-db! repo))]
      (when-not rows-opening
        (swap! *import-state assoc :rows-opening opening))
      (p/let [storage opening]
        (let [current (require-import-state! repo graph-id import-id)
              ready (merge (dissoc current :rows-opening) storage)]
          (reset! *import-state ready)
          ready)))))

(defn- datom->tx
  [{:keys [e a v]}]
  [:db/add e a v])

(def ^:private snapshot-local-only-attrs
  #{:block/tx-id})

(defn- import-datoms-batch!
  [conn aes-key graph-e2ee? datoms]
  (p/let [datoms-batch (if graph-e2ee?
                         (sync-crypt/<decrypt-snapshot-datoms-batch aes-key datoms)
                         datoms)
          datoms-batch (remove #(contains? snapshot-local-only-attrs (:a %))
                               datoms-batch)
          block-eids (into #{}
                           (comp (filter #(= :block/uuid (:a %)))
                                 (map :e))
                           datoms-batch)
          schema-tx-data (into [] (comp (filter #(= "db" (namespace (:a %))))
                                        (map datom->tx))
                               datoms-batch)
          regular-tx-data (into [] (comp (remove #(= "db" (namespace (:a %))))
                                         (map datom->tx))
                                datoms-batch)
          tx-id (inc (:max-tx @conn))
          tx-data (into (into schema-tx-data regular-tx-data)
                        (map (fn [block-eid]
                               [:db/add block-eid :block/tx-id tx-id]))
                        block-eids)]
    (when (seq tx-data)
      (d/transact! conn tx-data {:sync-download-graph? true}))))

(defn- schema-datom?
  [ident-eids schema-version-eid datom]
  (or (= schema-version-eid (:e datom))
      (and (contains? ident-eids (:e datom))
           (or (= :db/ident (:a datom))
               (= "db" (namespace (:a datom)))))))

(defn snapshot-datoms-in-import-order
  [conn]
  (let [db @conn
        schema-version-eid (some-> (d/entity db :logseq.kv/schema-version) :db/id)
        ident-eids (into #{}
                         (map :e)
                         (d/datoms db :avet :db/ident))
        schema-datom?* #(schema-datom? ident-eids schema-version-eid %)
        ordered-datoms (fn [pred]
                         (sequence
                          (comp (filter pred)
                                (map #(select-keys % [:e :a :v])))
                          (d/datoms db :eavt)))]
    (concat (ordered-datoms schema-datom?*)
            (ordered-datoms #(not (schema-datom?* %))))))

(defn- take-import-datoms-batch
  [datoms batch-size]
  (loop [batch (transient [])
         remaining (seq datoms)
         n 0]
    (if (or (nil? remaining)
            (>= n batch-size))
      [(persistent! batch) remaining]
      (recur (conj! batch (first remaining))
             (next remaining)
             (inc n)))))

(defn- <yield-next-tick
  []
  (js/Promise. (fn [resolve] (js/setTimeout resolve 0))))

(defn- log-import-progress!
  [graph-id import-id datoms-count]
  (when (pos? datoms-count)
    (let [{:keys [imported-datoms total-datoms]}
          (swap! *import-state
                 (fn [state]
                   (if (= import-id (:import-id state))
                     (update state :imported-datoms (fnil + 0) datoms-count)
                     state)))]
      (rtc-log-and-state/rtc-log :rtc.log/download
                                 {:sub-type :download-progress
                                  :graph-uuid graph-id
                                  :message (if (some? total-datoms)
                                             (str "Importing data " imported-datoms "/" total-datoms)
                                             (str "Importing data " imported-datoms))}))))

(defn- <replay-imported-rows!
  [{:keys [conn rows-db aes-key graph-e2ee? graph-id import-id repo]}]
  (let [source-storage (sync-temp-sqlite/new-temp-sqlite-storage rows-db)
        source-conn (common-sqlite/get-storage-conn source-storage db-schema/schema)]
    ;; The snapshot is rebuilt in batches, then persisted once as a complete database.
    (swap! conn assoc :skip-store? true)
    (-> (p/loop [remaining (seq (snapshot-datoms-in-import-order source-conn))]
          (when (seq remaining)
            (require-import-state! repo graph-id import-id)
            (let [[batch remaining'] (take-import-datoms-batch remaining snapshot-import-datoms-batch-size)]
              (p/let [_ (import-datoms-batch! conn aes-key graph-e2ee? batch)
                      _ (log-import-progress! graph-id import-id (count batch))
                      _ (<yield-next-tick)]
                (p/recur remaining')))))
        (p/then (fn []
                  (require-import-state! repo graph-id import-id)
                  (rtc-log-and-state/rtc-log :rtc.log/download
                                             {:sub-type :download-progress
                                              :graph-uuid graph-id
                                              :message "Saving data to DB"})
                  (d/store @conn)
                  (swap! (:atom conn) assoc :tx-tail [] :db-last-stored @conn)
                  nil))
        (p/finally (fn []
                     (swap! conn dissoc :skip-store?))))))

(defn- <prepare-import-with-key!
  [repo reset? graph-id graph-e2ee? total-datoms aes-key]
  (when (and graph-e2ee? (nil? aes-key))
    (fail-fast :db-sync/missing-field {:repo repo :field :aes-key}))
  (-> (p/let [close-db-f (require-thread-api-f! :thread-api/db-sync-close-db)
              unlink-db-f (require-thread-api-f! :thread-api/unsafe-unlink-db)
              invalidate-search-db-f (require-thread-api-f! :thread-api/db-sync-invalidate-search-db)
              create-or-open-db-f (require-thread-api-f! :thread-api/create-or-open-db)
              _ (when-let [state @*import-state]
                  (p/do!
                   (clear-import-state! (:import-id state))
                   (close-db-f (:repo state))))
              _ (when reset? (close-db-f repo))
              _ (when reset? (unlink-db-f repo))
              _ (when reset? (invalidate-search-db-f repo))
              import-id (str (random-uuid))
              _ (create-or-open-db-f repo {:close-other-db? true
                                           :sync-download-graph? true})
              conn (worker-state/get-datascript-conn repo)
              _ (when-not conn
                  (fail-fast :db-sync/missing-field {:repo repo :field :datascript-conn}))]
        (reset! *import-state {:aes-key aes-key
                               :conn conn
                               :graph-e2ee? graph-e2ee?
                               :graph-id graph-id
                               :import-id import-id
                               :imported-datoms 0
                               :rows-db nil
                               :rows-imported? false
                               :rows-pool nil
                               :repo repo
                               :total-datoms total-datoms})
        {:import-id import-id})
      (p/catch (fn [error]
                 (reset! *import-state nil)
                 (throw error)))))

(defn prepare-import!
  [repo reset? graph-id graph-e2ee? & [total-datoms]]
  (let [graph-e2ee? (if (nil? graph-e2ee?) true (true? graph-e2ee?))]
    (p/let [aes-key (when graph-e2ee?
                      (sync-crypt/<fetch-graph-aes-key-for-download graph-id))]
      (<prepare-import-with-key! repo reset? graph-id graph-e2ee? total-datoms aes-key))))

(defn import-rows-chunk!
  [rows graph-id import-id]
  (-> (p/let [state (require-import-state! nil graph-id import-id)
              _ (<ensure-import-rows-db! state)
              _ (import-rows-batch! (require-import-state! nil graph-id import-id) rows)
              _ (swap! *import-state
                       (fn [current]
                         (if (= import-id (:import-id current))
                           (assoc current :rows-imported? true)
                           current)))]
        true)
      (p/catch (fn [error]
                 (p/let [_ (when-not (= :db-sync/stale-import (:type (ex-data error)))
                             (clear-import-state! import-id))]
                   (throw error))))))

(defn finalize-import!
  [repo graph-id remote-tx import-id]
  (-> (p/let [state (require-import-state! repo graph-id import-id)
              _ (when (:rows-imported? state)
                  (<replay-imported-rows! state))
              result (complete-datoms-import! repo graph-id remote-tx)
              _ (clear-import-state! import-id)]
        result)
      (p/catch (fn [error]
                 (p/let [_ (when-not (= :db-sync/stale-import (:type (ex-data error)))
                             (clear-import-state! import-id))]
                   (throw error))))))

(defn- persist-downloaded-graph-metadata!
  [repo graph-id graph-e2ee?]
  (when-let [conn (worker-state/get-datascript-conn repo)]
    (ldb/transact! conn [(ldb/kv :logseq.kv/graph-uuid (uuid graph-id))
                         (ldb/kv :logseq.kv/graph-remote? true)
                         (ldb/kv :logseq.kv/graph-rtc-e2ee? (true? graph-e2ee?))]
      {:persist-op? false})
    (when (= :electron (get-in (platform/current) [:env :owner-source]))
      (client-op/mark-snapshot-assets-pending! repo graph-id))))

(defn download-graph-by-id!
  [repo graph-id graph-e2ee?]
  (let [base (sync-auth/http-base-url @worker-state/*db-sync-config)
        graph-e2ee? (if (nil? graph-e2ee?) true (true? graph-e2ee?))]
    (if (and (seq repo) (seq graph-id) (seq base))
      (let [stage* (atom :init)
            import-id* (atom nil)
            snapshot-url* (atom nil)
            log-f (fn [payload]
                    (rtc-log-and-state/rtc-log :rtc.log/download payload))]
        (-> (p/let [_ (log-f {:sub-type :download-progress
                              :graph-uuid graph-id
                              :message "Preparing graph snapshot download"})
                    _ (reset! stage* :fetch-snapshot-download)
                    snapshot-resp (fetch-json (str base "/sync/" graph-id "/snapshot/download")
                                              {:method "GET"}
                                              :sync/snapshot-download)
                    aes-key (when graph-e2ee?
                              (reset! stage* :prepare-e2ee)
                              (sync-crypt/<fetch-graph-aes-key-for-download graph-id))
                    _ (reset! stage* :fetch-snapshot-stream)
                    snapshot-url (snapshot-stream-request-url base graph-id (:url snapshot-resp))
                    _ (reset! snapshot-url* snapshot-url)
                    resp (js/fetch snapshot-url
                                   (clj->js (with-auth-headers {:method "GET"})))
                    _ (log-f {:sub-type :download-progress
                              :graph-uuid graph-id
                              :message "Start downloading graph snapshot"})]
              (when-not (.-ok resp)
                (throw (ex-info "snapshot download failed"
                                {:repo repo
                                 :status (.-status resp)})))
              (let [stream-t (.get (.-headers resp) "x-snapshot-t")
                    remote-tx (if stream-t (js/Number stream-t) (:t snapshot-resp))
                    _ (when-not (nat-int? remote-tx)
                        (throw (ex-info "invalid remote-tx when downloading graph"
                                        {:repo repo :remote-tx remote-tx})))
                    ensure-import! (fn []
                                     (if-let [import-id @import-id*]
                                       (p/resolved import-id)
                                       (p/let [_ (reset! stage* :prepare-import)
                                               {:keys [import-id]} (<prepare-import-with-key!
                                                                    repo true graph-id graph-e2ee? nil aes-key)]
                                         (reset! import-id* import-id)
                                         import-id)))]
                (p/let [_ (do
                            (reset! stage* :stream-snapshot)
                            (<stream-snapshot-row-batches!
                             resp
                             25000
                             (fn [rows]
                               (p/let [import-id (ensure-import!)]
                                 (import-rows-chunk! rows graph-id import-id)))))
                        _ (when-let [import-id @import-id*]
                            (reset! stage* :finalize-import)
                            (finalize-import! repo graph-id remote-tx import-id))]
                  (persist-downloaded-graph-metadata! repo graph-id graph-e2ee?)
                  (log-f {:sub-type :download-completed
                          :graph-uuid graph-id
                          :message "Graph is ready!"})
                  {:repo repo
                   :graph-id graph-id
                   :remote-tx remote-tx
                   :graph-e2ee? graph-e2ee?})))
            (p/catch (fn [error]
                       (p/let [_ (when-let [import-id @import-id*]
                                   (clear-import-state! import-id))]
                         (log-f {:sub-type :download-completed
                                 :graph-uuid graph-id
                                 :message "Graph snapshot download failed"})
                         (log/error :db-sync/download-graph-by-id-failed
                                    {:repo repo
                                     :graph-id graph-id
                                     :graph-e2ee? graph-e2ee?
                                     :stage @stage*
                                     :snapshot-url @snapshot-url*
                                     :error error
                                     :error-stack (when (instance? js/Error error)
                                                    (.-stack error))
                                     :error-cause (when (instance? js/Error error)
                                                    (some-> (.-cause error) (.-message)))})
                         (throw (ex-info "db-sync download failed"
                                        {:repo repo
                                         :graph-id graph-id
                                         :graph-e2ee? graph-e2ee?
                                         :stage @stage*
                                         :snapshot-url @snapshot-url*
                                         :code (:code (ex-data error))
                                         :error-message (or (ex-message error)
                                                             (when (instance? js/Error error)
                                                               (.-message error)))
                                         :error-cause (when (instance? js/Error error)
                                                        (some-> (.-cause error) (.-message)))}
                                         error)))))))
      (p/rejected (ex-info "db-sync missing graph download info"
                           {:repo repo
                            :graph-id graph-id
                            :base base})))))
