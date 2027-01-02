(ns logseq.db-sync.worker.handler.sync
  (:require [clojure.string :as string]
            [datascript.core :as d]
            [datascript.db :as ds-db]
            [lambdaisland.glogi :as log]
            [logseq.common.util :as common-util]
            [logseq.db :as ldb]
            [logseq.db-sync.batch :as batch]
            [logseq.db-sync.checksum :as sync-checksum]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.index :as index]
            [logseq.db-sync.protocol :as protocol]
            [logseq.db-sync.snapshot :as snapshot]
            [logseq.db-sync.storage :as storage]
            [logseq.db-sync.tx-sanitize :as tx-sanitize]
            [logseq.db-sync.worker.http :as http]
            [logseq.db-sync.worker.handler.discussion-push :as discussion-push]
            [logseq.db-sync.worker.handler.semantic :as semantic-handler]
            [logseq.db-sync.worker.routes.semantic :as semantic-routes]
            [logseq.db-sync.worker.routes.sync :as sync-routes]
            [logseq.db-sync.worker.ws :as ws]
            [promesa.core :as p]))

(def ^:private snapshot-download-batch-size 512)
(def ^:private snapshot-download-batch-bytes (* 1024 1024))
(def ^:private snapshot-upload-max-frame-bytes 1000000)
(def ^:private kvs-collection-interval 256)
(def ^:private kvs-delete-batch-size 256)
(defonce ^:private index-collections (js/WeakMap.))
;; (def ^:private snapshot-cache-control "private, max-age=300")
(def ^:private snapshot-content-type "application/transit+json")
(def ^:private snapshot-content-encoding "gzip")
(def ^:private snapshot-uploading-meta-key :snapshot-uploading?)
(def ^:private snapshot-staging-receipt-key :snapshot-staging-receipt)
(def ^:private snapshot-staging-attempt-key :snapshot-staging-attempt)
(def ^:private snapshot-upload-receipt-key :snapshot-upload-receipt)
(def ^:private large-tx-min-items 500)
(def ^:private large-tx-max-chunk-items 500)
(def ^:private history-default-limit 1024)
(def ^:private history-max-limit 4096)
(def ^:private history-projection-default-limit 512)
(def ^:private history-projection-max-limit 2048)
;; 10m
;; (def ^:private snapshot-multipart-part-size (* 10 1024 1024))

(defn parse-int [value]
  (when (some? value)
    (let [n (js/parseInt value 10)]
      (when-not (js/isNaN n)
        n))))

(defn- ensure-schema! [^js self]
  (when-not (true? (.-schema-ready self))
    (try
      (storage/init-schema! (.-sql self))
      (catch :default e
        ;; Schema may already exist. If DDL writes are rejected, probe
        ;; existing tables before deciding this is a fatal error.
        (try
          (common/sql-exec (.-sql self) "select 1 from kvs limit 1")
          (common/sql-exec (.-sql self) "select t, tx, outliner_op, tx_id from tx_log limit 1")
          (common/sql-exec (.-sql self) "select 1 from sync_meta limit 1")
          (catch :default _
            (throw e)))))
    (set! (.-schema-ready self) true)))

(defn- ensure-conn! [^js self]
  (ensure-schema! self)
  (when-not (.-conn self)
    (set! (.-conn self) (storage/open-conn (.-sql self)))))

(defn t-now [^js self]
  (ensure-schema! self)
  (storage/get-t (.-sql self)))

(defn- snapshot-upload-phase [^js self]
  (ensure-schema! self)
  (storage/get-meta (.-sql self) snapshot-uploading-meta-key))

(defn snapshot-upload-finished? [^js self]
  (and (some? (.-sql self)) (not (contains? #{"true" "publishing"} (snapshot-upload-phase self)))))

(defn current-checksum [^js self]
  (ensure-schema! self)
  (storage/get-checksum (.-sql self)))

(defn- maybe-collect-index-rows! [^js self t]
  ;; Addresses are immutable and allocated monotonically within one connection.
  ;; A replacement snapshot may reuse them, so never carry work across connections.
  (when-let [conn (.-conn self)]
    (let [[previous pending] (.get index-collections conn)
          due? (>= (- t (or previous 0)) kvs-collection-interval)]
      ;; Semantic reads and snapshot streams may still need old nodes.
      (when (and (or pending due?) (zero? (or (.-graph-readers self) 0))
                 (snapshot-upload-finished? self))
        (let [sql (.-sql self)
              batches (or pending (storage/unused-index-batches sql kvs-delete-batch-size kvs-collection-interval))]
          (when-let [batch (first batches)]
            (storage/delete-index-batch! sql batch))
          (.set index-collections conn [(if pending previous t) (next batches)]))))))

(defn- retain-graph-reader! [^js self]
  (set! (.-graph-readers self) (inc (or (.-graph-readers self) 0)))
  (fn [] (set! (.-graph-readers self) (dec (.-graph-readers self)))))

(defn- <drain-asset-deletions! [^js self ^js bucket graph-id]
  (let [sql (.-sql self)]
    (p/loop []
      (when-let [deletions (seq (storage/pending-asset-deletions sql (common/now-ms)))]
        ;; Semantic uploads use the original extension. Sync uploads use
        ;; the URL pathname, which escapes spaces and non-ASCII characters.
        (p/let [_ (p/all (for [[id ext] deletions
                               :when (not (d/entity @(.-conn self) [:block/uuid id]))
                               suffix (distinct [ext (js/encodeURI ext) (js/encodeURIComponent ext)])]
                           (.delete bucket (str graph-id "/" id "." suffix))))]
          (storage/complete-asset-deletions! sql deletions)
          (p/recur))))))

(defn- schedule-asset-cleanup! [^js self graph-id]
  (when-let [bucket (some-> self .-env .-LOGSEQ_SYNC_ASSETS)]
    (when (and (seq graph-id) (.-conn self))
      ;; Serialize drains per graph. Failed work stays journaled for the next write.
      (let [previous (.-assetCleanup self)
            cleanup (-> (p/let [_ previous]
                          (<drain-asset-deletions! self bucket graph-id))
                        (p/catch (fn [error]
                                   (log/error :db-sync/asset-delete-failed {:error error}))))]
        (set! (.-assetCleanup self) cleanup)
        (when (some-> self .-state .-waitUntil)
          (.waitUntil (.-state self) cleanup))))))

(defn- handle-semantic-request [^js self context]
  (when (.-schema-ready self)
    (maybe-collect-index-rows! self (t-now self)))
  (let [release-reader! (retain-graph-reader! self)
        release! (fn []
                   (release-reader!)
                   (when (= "DELETE" (.-method (:request context)))
                     (schedule-asset-cleanup! self (.get (.-searchParams (:url context)) "graph-id"))))]
    (try
      (let [response (semantic-handler/handle context)]
        (if (p/promise? response)
          (p/finally response release!)
          (do (release!) response)))
      (catch :default error
        (release!)
        (throw error)))))

(defn- <set-graph-ready-for-use!
  [^js self graph-id graph-ready-for-use?]
  (if-let [db (some-> self .-env (aget "DB"))]
    (p/let [result (index/<graph-ready-for-use-set! db graph-id graph-ready-for-use?)
            meta (some-> result (aget "meta"))
            rows-affected (or (some-> meta (aget "changes"))
                              (some-> meta (aget "rows_written"))
                              (some-> result (aget "changes"))
                              (some-> result (aget "rows_written")))]
      (when (or (nil? result)
                (false? (some-> result (aget "success"))))
        (throw (ex-info "failed to persist graph_ready_for_use"
                        {:type :db-sync/graph-ready-for-use-set-failed
                         :graph-id graph-id
                         :graph-ready-for-use? graph-ready-for-use?
                         :result result})))
      (when (and (number? rows-affected)
                 (<= rows-affected 0))
        (throw (ex-info "graph_ready_for_use update affected no rows"
                        {:type :db-sync/graph-ready-for-use-set-no-rows
                         :graph-id graph-id
                         :graph-ready-for-use? graph-ready-for-use?
                         :rows-affected rows-affected
                         :result result})))
      result)
    (p/rejected (ex-info "missing DB binding for graph_ready_for_use update"
                         {:type :db-sync/missing-db-binding
                          :graph-id graph-id
                          :graph-ready-for-use? graph-ready-for-use?}))))

(defn- with-snapshot-upload-request [^js self busy-result f]
  ;; Serialize snapshot writes and publication retries without retaining request bodies.
  (if (.-snapshot-upload-request-active self)
    (p/resolved busy-result)
    (do
      (set! (.-snapshot-upload-request-active self) true)
      (-> (p/then (p/resolved nil) (fn [_] (f)))
          (p/finally #(set! (.-snapshot-upload-request-active self) false))))))

(defn- <complete-snapshot-publication!
  [^js self graph-id]
  (p/let [_ (<set-graph-ready-for-use! self graph-id true)]
    (if (and (not (.-admin-reset-task self))
             (= "publishing" (snapshot-upload-phase self)))
      (do (storage/set-meta! (.-sql self) snapshot-uploading-meta-key false)
          true)
      false)))

(defn- store-verified-graph!
  [sql conn change-mode? checksum]
  (let [before @conn]
    (try
      (storage/with-sql-transaction!
        sql
        (fn []
          (when change-mode?
            (d/transact! conn [{:db/ident :logseq.kv/graph-rtc-e2ee?
                                :kv/value true}]
                          {:db-sync/skip-tx-log? true}))
          (when checksum
            (storage/set-verified-checksum! sql checksum))))
      (catch :default error
        (reset! conn before)
        (throw error)))))

(defn- <verify-stored-checksum!
  [^js self expected-e2ee? mismatch?]
  (let [sql (.-sql self)
        phase (snapshot-upload-phase self)
        head (storage/get-t sql)
        stored (storage/get-checksum sql)
        has-history? (or (pos? head)
                         (some? stored)
                         (and (= "false" phase) (storage/snapshot-index-complete? sql)))
        ;; Existing digests stay usable until a client reports a difference at this head.
        verify-checksum? (and has-history?
                              (or (not (sync-checksum/valid-checksum? stored))
                                  (and mismatch? (not (storage/verified-checksum? sql)))))]
    (if-not (or expected-e2ee? verify-checksum?)
      (p/resolved true)
      (do
        (ensure-conn! self)
        (let [conn (.-conn self)
              before @conn
              current-e2ee? (ldb/get-graph-rtc-e2ee? before)
              change-mode? (and expected-e2ee? (not current-e2ee?))]
          (if (or verify-checksum? (and has-history? change-mode?))
            ;; The bounded scan releases weakly held index nodes between turns.
            (let [validation (js/AbortController.)
                  signal (.-signal validation)
                  release! (retain-graph-reader! self)]
              (set! (.-admission-checksum-validation self) validation)
              (-> (p/let [checksum (sync-checksum/<recompute-checksum-in-mode
                                    before (or expected-e2ee? current-e2ee?) signal)]
                    (if (and checksum
                             (not (.-aborted signal))
                             (not (.-admin-reset-task self))
                             (identical? conn (.-conn self))
                             (identical? before @conn)
                             (identical? sql (.-sql self))
                             (= phase (snapshot-upload-phase self))
                             (= stored (storage/get-checksum sql))
                             (= head (storage/get-t sql)))
                      (do (store-verified-graph! sql conn change-mode? checksum)
                          true)
                      false))
                  (p/finally (fn []
                               (set! (.-admission-checksum-validation self) nil)
                               (release!)))))
            (do
              (when change-mode? (store-verified-graph! sql conn true nil))
              (p/resolved true))))))))

(defn- <ready-published-graph?
  [^js self graph-id]
  (if-let [db (some-> self .-env (aget "DB"))]
    (p/let [{:keys [graph-ready-for-use? graph-e2ee?]} (index/<graph-sync-settings db graph-id)]
      (cond
        (or (false? graph-ready-for-use?)
            (not (snapshot-upload-finished? self))
            (.-admin-reset-task self))
        false

        :else (<verify-stored-checksum! self graph-e2ee? false)))
    (<verify-stored-checksum! self false false)))

(defn- <check-ready-for-sync?
  [^js self graph-id]
  (case (snapshot-upload-phase self)
    "true" (p/resolved false)
    "publishing"
    (with-snapshot-upload-request
      self false
      (fn []
        (p/catch (p/let [published? (<complete-snapshot-publication! self graph-id)]
                   (if published? (<ready-published-graph? self graph-id) false))
                 (fn [error]
                   (log/warn :db-sync/snapshot-publication-retry-failed
                             {:graph-id graph-id :error error})
                   false))))
    (<ready-published-graph? self graph-id)))

(defn <ready-for-sync?
  [^js self graph-id]
  ;; Concurrent HTTP requests and sockets waking from hibernation share
  ;; the same admission check.
  (if-let [admission (.-sync-admission self)]
    (if (= graph-id (:graph-id admission))
      (:task admission)
      (p/resolved false))
    (let [task (-> (p/resolved nil)
                   (p/then (fn [_] (<check-ready-for-sync? self graph-id)))
                   (p/finally #(set! (.-sync-admission self) nil)))]
      (set! (.-sync-admission self) {:graph-id graph-id :task task})
      task)))

(defn- <verify-reported-mismatch! [^js self]
  ;; Share the scan, not the HTTP response. Each caller checks its own cursor.
  (or (.-checksum-repair self)
      (let [task (-> (<verify-stored-checksum! self false true)
                     (p/finally #(set! (.-checksum-repair self) nil)))]
        (set! (.-checksum-repair self) task)
        task)))

(defn- import-snapshot-rows!
  [sql table rows]
  (when (seq rows)
    (doseq [batch (batch/rows->insert-batches table rows nil)]
      (let [sql-str (:sql batch)
            args (:args batch)]
        (apply common/sql-exec sql sql-str args)))))

(defn- reset-import!
  [sql]
  (common/sql-exec sql "delete from kvs")
  (common/sql-exec sql "delete from tx_log")
  (common/sql-exec sql "delete from sync_meta")
  (storage/reset-history! sql)
  (storage/set-t! sql 0))

(defn- graph-id-from-sync-path
  [^js url]
  (let [path (.-pathname url)
        prefix "/sync/"]
    (when (string/starts-with? path prefix)
      (let [rest-path (subs path (count prefix))
            slash-idx (or (string/index-of rest-path "/") -1)
            graph-id (if (neg? slash-idx)
                       rest-path
                       (subs rest-path 0 slash-idx))]
        (when (seq graph-id)
          graph-id)))))

(defn graph-id-from-request [request]
  (let [header-id (.get (.-headers request) "x-graph-id")
        url (js/URL. (.-url request))
        param-id (.get (.-searchParams url) "graph-id")
        graph-id (or header-id param-id (graph-id-from-sync-path url))]
    (when (seq graph-id)
      graph-id)))

;; (defn- snapshot-key [graph-id snapshot-id]
;;   (str graph-id "/" snapshot-id ".snapshot"))

;; (defn- snapshot-url [request graph-id snapshot-id]
;;   (let [url (js/URL. (.-url request))]
;;     (str (.-origin url) "/assets/" graph-id "/" snapshot-id ".snapshot")))

(defn- snapshot-stream-url [request graph-id]
  (let [url (js/URL. (.-url request))]
    (str (.-origin url) "/sync/" graph-id "/snapshot/stream")))

(defn- maybe-decompress-stream [stream encoding]
  (if (and (= encoding snapshot-content-encoding) (exists? js/DecompressionStream))
    (.pipeThrough stream (js/DecompressionStream. "gzip"))
    stream))

(defn- maybe-compress-stream [stream]
  (.pipeThrough stream (js/CompressionStream. snapshot-content-encoding)))

(defn- snapshot-stream-gzip-enabled?
  [^js self]
  (let [v (some-> self .-env (aget "DB_SYNC_SNAPSHOT_STREAM_GZIP"))]
    (cond
      (nil? v) true
      (false? v) false
      (string? v) (not (contains? #{"false" "0" "off" "no"}
                                   (string/lower-case v)))
      :else (boolean v))))

;; (defn- <buffer-stream
;;   [stream]
;;   (p/let [resp (js/Response. stream)
;;           buf (.arrayBuffer resp)]
;;     buf))

;; (defn- ->uint8 [data]
;;   (cond
;;     (instance? js/Uint8Array data) data
;;     (instance? js/ArrayBuffer data) (js/Uint8Array. data)
;;     :else (js/Uint8Array. data)))

;; (defn- concat-uint8 [^js a ^js b]
;;   (cond
;;     (nil? a) b
;;     (nil? b) a
;;     :else
;;     (let [out (js/Uint8Array. (+ (.-byteLength a) (.-byteLength b)))]
;;       (.set out a 0)
;;       (.set out b (.-byteLength a))
;;       out)))

(defn- frame-bytes
  [^js data]
  (let [len (.-byteLength data)
        out (js/Uint8Array. (+ 4 len))
        view (js/DataView. (.-buffer out))]
    (.setUint32 view 0 len false)
    (.set out data 4)
    out))

(defn- snapshot-export-stream [^js self {:keys [metadata-rows node-addresses]}]
  (let [sql (.-sql self)
        remaining (volatile! node-addresses)
        metadata (volatile! metadata-rows)
        release! (retain-graph-reader! self)]
    (js/ReadableStream.
     (clj->js
      {:cancel (fn [_reason] (release!))
       :pull (fn [controller]
               (try
                 (let [batch (if-let [row (first @metadata)]
                               (do (vswap! metadata next) [row])
                               (let [addresses @remaining
                                     end (min (count addresses) snapshot-download-batch-size)
                                     rows (when (pos? end)
                                            (storage/snapshot-node-page
                                             sql (subvec addresses 0 end) snapshot-download-batch-bytes))]
                                 (vreset! remaining (subvec addresses (count rows)))
                                 rows))]
                   (when (seq batch)
                     (.enqueue controller (frame-bytes (snapshot/encode-rows batch))))
                   (when (and (empty? @metadata) (empty? @remaining))
                     (.close controller)
                     (release!)))
                 (catch :default error
                   (release!)
                   (throw error))))}))))

;; (defn- upload-multipart!
;;   [^js bucket key stream opts]
;;   (p/let [^js upload (.createMultipartUpload bucket key opts)]
;;     (let [reader (.getReader stream)]
;;       (-> (p/loop [buffer nil
;;                    part-number 1
;;                    parts []]
;;             (p/let [chunk (.read reader)]
;;               (if (.-done chunk)
;;                 (cond
;;                   (and buffer (pos? (.-byteLength buffer)))
;;                   (p/let [^js resp (.uploadPart upload part-number buffer)
;;                           parts (conj parts {:partNumber part-number :etag (.-etag resp)})]
;;                     (p/let [_ (.complete upload (clj->js parts))]
;;                       {:ok true}))

;;                   (seq parts)
;;                   (p/let [_ (.complete upload (clj->js parts))]
;;                     {:ok true})

;;                   :else
;;                   (p/let [_ (.abort upload)]
;;                     (.put bucket key (js/Uint8Array. 0) opts)))
;;                 (let [value (.-value chunk)
;;                       buffer (concat-uint8 buffer (->uint8 value))]
;;                   (if (>= (.-byteLength buffer) snapshot-multipart-part-size)
;;                     (let [part (.slice buffer 0 snapshot-multipart-part-size)
;;                           rest-parts (.slice buffer snapshot-multipart-part-size (.-byteLength buffer))]
;;                       (p/let [^js resp (.uploadPart upload part-number part)
;;                               parts (conj parts {:partNumber part-number :etag (.-etag resp)})]
;;                         (p/recur rest-parts (inc part-number) parts)))
;;                     (p/recur buffer part-number parts))))))
;;           (p/catch (fn [error]
;;                      (.abort upload)
;;                      (throw error)))))))

(defn- read-snapshot-stream! [stream on-rows!]
  (let [reader (.getReader stream)
        total-count (volatile! 0)
        {:keys [feed! finish!]}
        (snapshot/framed-reader snapshot-upload-max-frame-bytes
                                (fn [rows]
                                  (when (seq rows)
                                    (on-rows! rows)
                                    (vswap! total-count + (count rows)))))]
    (-> (p/loop []
          (p/let [chunk (.read reader)]
            (if (.-done chunk)
              (do
                (finish!)
                @total-count)
              (do
                (feed! (.-value chunk))
                (p/recur)))))
        (p/finally #(.releaseLock reader)))))

(defn- import-snapshot-stream! [sql stream]
  (read-snapshot-stream! stream #(import-snapshot-rows! sql "kvs" %)))

(defn pull-response [^js self since]
  (let [head-t (t-now self)
        txs (storage/fetch-tx-page (.-sql self) since head-t)
        page-t (or (:t (peek txs)) head-t)
        partial? (< page-t head-t)
        checksum (when-not partial? (current-checksum self))]
    (cond-> {:type "pull/ok"
             :t page-t
             :txs txs}
      partial? (assoc :head-t head-t)
      (string? checksum) (assoc :checksum checksum))))

(defn- block-uuid-lookup-ref
  [entity-id]
  (when (and (sequential? entity-id)
             (= :block/uuid (first entity-id))
             (uuid? (second entity-id)))
    (second entity-id)))

(defn- missing-block-uuids-from-error
  [error]
  (loop [e error
         result []]
    (if e
      (let [missing-uuid (block-uuid-lookup-ref (:entity-id (ex-data e)))]
        (recur (ex-cause e)
               (cond-> result
                 missing-uuid (conj missing-uuid))))
      (-> result distinct vec))))

(defn- retryable-tx-error?
  [error]
  (loop [current-error error]
    (if current-error
      (let [data (ex-data current-error)]
        ;; Data errors need repair, not repeated uploads. Preserve unknown
        ;; failures in the outbox because storage can fail after any write.
        (if (or (:error data)
                (contains? data :errors)
                (= :db-sync/empty-delete-tx (:type data)))
          false
          (recur (ex-cause current-error))))
      true)))

(def ^:private delete-outliner-ops
  #{:delete-blocks
    :delete-page})

(defn- request-context->tx-meta
  [{:keys [graph-id client-revision username]}]
  (cond-> {}
    graph-id (assoc :graph-id graph-id)
    client-revision (assoc :client-revision client-revision)
    username (assoc :username username)))

(defn- tempid?
  [value]
  (or (and (integer? value) (neg? value))
      (string? value)))

(defn- ref-attr?
  [db attr]
  (or (= :db.type/ref (get-in (d/schema db) [attr :db/valueType]))
      (= :db.type/ref (:db/valueType (d/entity db attr)))))

(defn- declared-ref-attrs
  "Ref properties whose declaration can become visible before a later chunk."
  [db tx-data]
  (let [declarations
        (reduce (fn [acc item]
                  (cond
                    (and (map? item)
                         (or (contains? item :db/ident) (contains? item :db/valueType)))
                    (if-let [entity (or (:db/id item) (:db/ident item))]
                      (update acc entity merge (select-keys item [:db/ident :db/valueType]))
                      acc)

                    (and (vector? item) (= :db/add (first item))
                         (contains? #{:db/ident :db/valueType} (nth item 2 nil)))
                    (let [[_ entity attr value] item]
                      (assoc-in acc [entity attr] value))

                    :else acc))
                {} tx-data)]
    (into #{}
          (keep (fn [[entity declaration]]
                  (when (= :db.type/ref (:db/valueType declaration))
                    (or (:db/ident declaration)
                        (when-not (tempid? entity)
                          (:db/ident (d/entity db entity)))))))
          declarations)))

(defn- cardinality-many-attr?
  [db attr]
  (= :db.cardinality/many
     (or (get-in (d/schema db) [attr :db/cardinality])
         (:db/cardinality (d/entity db attr)))))

(defn- replaced-value-attrs
  "The [entity attr] pairs whose cardinality-one value the tx retracts on an
  existing entity. Each chunk is applied as its own transaction, so such a
  retract sent ahead of the add of the new value can leave the entity without
  a required attribute and be rejected."
  [db tx-data]
  (into #{}
        (keep (fn [item]
                (when (and (vector? item)
                           (= :db/retract (first item))
                           (<= 4 (count item)))
                  (let [[_op entity attr] item]
                    (when (and (not (tempid? entity))
                               (not (cardinality-many-attr? db attr)))
                      [entity attr])))))
        tx-data))

(defn- keep-value-replacement
  [keys replaced entity attr]
  (cond-> keys
    (contains? replaced [entity attr]) (conj [::value-replacement entity attr])))

(defn- map-group-keys
  [db ref? replaced item]
  (letfn [(from-ref [keys attr reverse? value]
            (if (and (coll? value) (not (map? value))
                     (not (and (= 2 (count value))
                               (ds-db/is-attr? db (first value) :db.unique/identity))))
              (reduce (fn [keys v] (from-ref keys attr reverse? v)) keys value)
              (let [entity (if (map? value) (:db/id value) value)
                    keys (if reverse?
                           (keep-value-replacement keys replaced entity attr)
                           keys)]
                (cond
                  (tempid? value) (conj keys value)
                  (map? value) (from-entity keys value)
                  :else keys))))
          (from-entity [keys entity]
            (reduce-kv
             (fn [keys attr value]
               (if (= :db/id attr)
                 (cond-> keys (tempid? value) (conj value))
                 (let [reverse? (ds-db/reverse-ref? attr)
                       attr* (if reverse? (ds-db/reverse-ref attr) attr)
                       keys (if reverse?
                              keys
                              (keep-value-replacement keys replaced (:db/id entity) attr*))]
                   (if (ref? attr*) (from-ref keys attr* reverse? value) keys))))
             keys entity))]
    (from-entity #{} item)))

(defn- tx-item-group-keys
  "Keys of the groups a tx item belongs to. Items sharing a key stay in one
  chunk: those of a tempid, which resolves within a transaction, and the
  writes to the same cardinality-one field in `replaced`."
  [db ref? replaced item]
  (cond
    (map? item)
    (map-group-keys db ref? replaced item)

    (and (vector? item)
         (contains? #{:db/add :db/retract :db/cas :db.fn/cas} (first item))
         (<= 4 (count item)))
    (let [[_ entity attr value] item]
      (cond-> (keep-value-replacement #{} replaced entity attr)
        (tempid? entity) (conj entity)
        (and (tempid? value) (ref? attr)) (conj value)))

    (and (tx-sanitize/retract-entity-op? item)
         (tempid? (second item)))
    #{(second item)}

    :else
    #{}))

(defn- merge-ranges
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

(defn- delete-hierarchy-range
  [tx-data]
  (let [retract-index (first (keep-indexed #(when (tx-sanitize/retract-entity-op? %2) %1) tx-data))
        hierarchy-index (last (keep-indexed #(when (tx-sanitize/hierarchy-attr-op? %2) %1) tx-data))]
    ;; Deleting the old page removes its incoming refs. Apply the moves and
    ;; the derived page refs before validating the surviving descendants.
    (when (and retract-index hierarchy-index (< retract-index hierarchy-index))
      [retract-index hierarchy-index])))

(defn- group-range-by-start
  [db tx-data outliner-op]
  (let [replaced (replaced-value-attrs db tx-data)
        declared-refs (declared-ref-attrs db tx-data)
        ref? (fn [attr] (or (contains? declared-refs attr) (ref-attr? db attr)))
        ranges-by-key
        (reduce-kv
         (fn [acc idx item]
           (reduce (fn [acc* group-key]
                     (update acc* group-key
                             (fn [[start end]]
                               [(if (some? start) (min start idx) idx)
                                (if (some? end) (max end idx) idx)])))
                   acc
                   (tx-item-group-keys db ref? replaced item)))
         {}
         tx-data)
        delete-range (when (contains? delete-outliner-ops outliner-op)
                       (delete-hierarchy-range tx-data))
        ranges (cond-> (vals ranges-by-key) delete-range (conj delete-range))]
    (into {} (map (fn [[start end]] [start end])
                  (merge-ranges ranges)))))

(defn- next-ordered-tx-group
  [tx-data range-by-start idx]
  (if-let [end (get range-by-start idx)]
    [(inc end) (subvec tx-data idx (inc end))]
    [(inc idx) [(nth tx-data idx)]]))

(defn- order-retractions
  [db tx-data]
  ;; Each journal chunk must leave live blocks with their parent and page.
  ;; Visit the selected dependents before retracting a parent or page.
  (let [ids (mapv #(d/entid db (second %)) tx-data)
        items-by-id (reduce-kv (fn [result index id]
                                 (update result id (fnil conj []) (nth tx-data index)))
                               {} ids)
        selected (disj (set ids) nil)
        dependents (fn [id]
                     (into []
                           (comp (map :e) (filter selected) (map #(vector % false)))
                           (concat (d/datoms db :avet :block/parent id)
                                   (d/datoms db :avet :block/page id))))]
    (loop [pending (into [] (comp (remove nil?) (map #(vector % false))) (rseq ids))
           visiting #{}
           done #{}
           ordered []]
      (if-let [[id emit?] (peek pending)]
        (let [rest (pop pending)]
          (cond
            emit? (recur rest (disj visiting id) (conj done id)
                         (into ordered (get items-by-id id)))
            (contains? done id) (recur rest visiting done ordered)
            ;; Leave invalid cyclic hierarchies to the existing apply path.
            (contains? visiting id) tx-data
            :else (recur (into (conj rest [id true]) (dependents id))
                         (conj visiting id) done ordered)))
        (into ordered (get items-by-id nil))))))

(defn- order-delete-tail
  [db outliner-op tx-data]
  (if (and (or (contains? delete-outliner-ops outliner-op)
               (= :recycle-delete-permanently outliner-op))
           (not-any? tx-sanitize/hierarchy-attr-op? tx-data))
    ;; Normalization puts retractions after the other writes, which can
    ;; include cleanup of references from surviving blocks.
    (let [tail-size (count (take-while tx-sanitize/retract-entity-op? (rseq tx-data)))
          start (- (count tx-data) tail-size)]
      (if (pos? tail-size)
        (into (subvec tx-data 0 start) (order-retractions db (subvec tx-data start)))
        tx-data))
    tx-data))

(defn- reduce-ordered-tx-chunks
  [db outliner-op f init tx-data]
  (let [tx-data (order-delete-tail db outliner-op (vec tx-data))
        item-count (count tx-data)
        range-by-start (group-range-by-start db tx-data outliner-op)]
    (loop [idx 0
           chunk []
           acc init]
      (if (< idx item-count)
        (let [[next-idx group] (next-ordered-tx-group tx-data range-by-start idx)
              next-count (+ (count chunk) (count group))]
          (if (and (seq chunk)
                   (> next-count large-tx-max-chunk-items))
            (recur idx [] (f acc chunk))
            (recur next-idx (into chunk group) acc)))
        (cond-> acc
          (seq chunk) (f chunk))))))

(defn- large-tx?
  [tx-data]
  (>= (count tx-data) large-tx-min-items))

(defn- apply-client-tx-meta
  [db request-context {:keys [outliner-op tx-id]}]
  (cond-> (merge {:op :apply-client-tx}
                 (request-context->tx-meta request-context))
    (ldb/get-graph-rtc-e2ee? db)
    (assoc :skip-ref-title-rewrite? true)

    outliner-op
    (assoc :outliner-op outliner-op)
    tx-id
    (assoc :tx-id tx-id)
    (= outliner-op :db-migrate)
    (assoc :db-migrate? true
           :skip-validate-db? true)))

(defn- apply-large-tx-entry!
  [conn tx-data {:keys [tx-id outliner-op] :as entry} request-context]
  (let [tx-meta (apply-client-tx-meta @conn request-context entry)]
    (log/info :db-sync/apply-large-tx-entry-start
              {:graph-id (:graph-id request-context)
               :tx-id tx-id
               :outliner-op outliner-op
               :tx-count (count tx-data)
               :max-chunk-items large-tx-max-chunk-items})
    (try
      (let [chunk-count (reduce-ordered-tx-chunks
                         @conn outliner-op
                         (fn [n chunk]
                           (ldb/transact! conn chunk tx-meta)
                           (inc n))
                         0 tx-data)]
        (log/info :db-sync/apply-large-tx-entry-done
                  {:graph-id (:graph-id request-context)
                   :tx-id tx-id
                   :outliner-op outliner-op
                   :tx-count (count tx-data)
                   :chunk-count chunk-count}))
      true
      (catch :default error
        (log/info :db-sync/apply-large-tx-entry-failed
                  {:graph-id (:graph-id request-context)
                   :tx-id tx-id
                   :outliner-op outliner-op
                   :tx-count (count tx-data)})
        (throw error)))))

(defn- sanitize-tx-entry
  [db {:keys [tx outliner-op] :as tx-entry}]
  (let [input-tx-data (try
                        (protocol/transit->tx tx)
                        (catch :default error
                          (throw (ex-info "Invalid transaction payload"
                                          {:error :db-sync/invalid-field} error))))
        tx-data (tx-sanitize/sanitize-tx db
                                         input-tx-data
                                         {:drop-missing-retract-ops? (or (= outliner-op :fix)
                                                                         (contains? delete-outliner-ops outliner-op))
                                          :drop-ops-targeting-retracted-entities? (contains? delete-outliner-ops
                                                                                             outliner-op)
                                          :retract-touched-descendants? (contains? delete-outliner-ops outliner-op)})]
    {:input-tx-data input-tx-data
     :tx-data tx-data
     :tx-entry tx-entry}))

(defn- confirm-empty-tx!
  [sql db {:keys [tx-id outliner-op]}]
  (when tx-id
    (let [new-t (inc (storage/get-t sql))]
      (storage/append-tx! sql new-t (protocol/tx->transit []) (common/now-ms) outliner-op tx-id)
      (storage/set-t! sql new-t)
      (when (nil? (storage/get-checksum sql))
        (storage/set-verified-checksum! sql (sync-checksum/recompute-checksum db)))
      true)))

(defn- apply-tx-entry!
  ([conn tx-entry]
   (apply-tx-entry! nil conn tx-entry nil))
  ([^js self conn {:keys [outliner-op] :as tx-entry} request-context]
   (let [db-before @conn
         sql (when self (.-sql self))
         apply-entry (fn []
                       (let [{:keys [input-tx-data tx-data]} (sanitize-tx-entry db-before tx-entry)
                             t-before (when sql (storage/get-t sql))
                             applied? (if (seq tx-data)
                                        (if (and (not= outliner-op :db-migrate)
                                                 (large-tx? tx-data))
                                          (apply-large-tx-entry! conn tx-data tx-entry request-context)
                                          (do
                                            (ldb/transact! conn tx-data (apply-client-tx-meta db-before request-context tx-entry))
                                            true))
                                        (if (and (contains? delete-outliner-ops outliner-op)
                                                 (empty? input-tx-data))
                                          (throw (ex-info "delete tx input is empty"
                                                          {:type :db-sync/empty-delete-tx
                                                           :outliner-op outliner-op}))
                                          false))]
                         ;; A successful no-op also needs a durable confirmation after a lost response.
                         (if (and sql (= t-before (storage/get-t sql)))
                           (boolean (confirm-empty-tx! sql db-before tx-entry))
                           applied?)))]
     (try
       (if sql
         (storage/with-sql-transaction! sql apply-entry)
         (apply-entry))
       (catch :default e
         ;; The inner DataScript store may have reloaded before SQLite rolled
         ;; back. Reload the committed DB and its tail together before retrying.
         (try
           (when-not (and sql (ldb/reload-conn-from-storage! conn))
             (reset! conn db-before))
           (catch :default reload-error
             (set! (.-conn self) nil)
             (log/error :db-sync/reload-after-rollback-failed reload-error)
             (throw reload-error)))
         ;; Rebase/fix txs are inferred from history and can become stale after remote deletes.
         (if (and (contains? #{:rebase :fix} outliner-op)
                  (= :entity-id/missing (:error (ex-data e))))
           (do
             (log/warn :db-sync/drop-stale-rebase-tx
                       {:outliner-op outliner-op :tx (:tx tx-entry) :error (str e)})
             (if sql
               (boolean (storage/with-sql-transaction! sql #(confirm-empty-tx! sql db-before tx-entry)))
               false))
           (throw e)))))))

(defn- apply-tx! [^js self tx-entries request-context]
  (let [sql (.-sql self)]
    (ensure-conn! self)
    (let [conn (.-conn self)
          env (.-env self)
          {:keys [account graph-id]} request-context
          push? (and account env (discussion-push/enabled? env))
          apply-entry (fn [entry]
                        (if-not push?
                          (apply-tx-entry! self conn entry request-context)
                          (let [events (volatile! [])]
                            (d/listen! conn ::discussion-push
                                       (fn [{:keys [db-before db-after tx-data]}]
                                         (vswap! events into
                                                 (discussion-push/event-routes db-before db-after tx-data account))))
                            (try
                              (let [applied? (apply-tx-entry! self conn entry request-context)]
                                (when-let [queue (discussion-push/<queue-events! env graph-id account @events)]
                                  (.waitUntil (.-state self)
                                              (p/catch queue (fn [_]
                                                               (log/warn :db-sync/discussion-push-queue-failed
                                                                         {:graph-id graph-id})))))
                                applied?)
                              (finally (d/unlisten! conn ::discussion-push))))))]
      (loop [remaining tx-entries
             applied? false
             successful-tx-ids []]
        (if-let [tx-entry (first remaining)]
          (let [tx-id (:tx-id tx-entry)
                applied-entry? (try
                                 (boolean (apply-entry tx-entry))
                                 (catch :default e
                                   (log/error :db-sync/transact-failed e)
                                   (let [missing-block-uuids (missing-block-uuids-from-error e)]
                                     (throw (ex-info "tx entry apply failed"
                                                     (cond-> {:type :db-sync/tx-entry-failed
                                                              :successful-tx-ids successful-tx-ids}
                                                       tx-id (assoc :failed-tx-id tx-id)
                                                       (seq missing-block-uuids)
                                                       (assoc :missing-block-uuids missing-block-uuids))
                                                     e)))))
                next-successful-tx-ids (cond-> successful-tx-ids
                                         tx-id (conj tx-id))]
            (recur (next remaining)
                   (or applied? applied-entry?)
                   next-successful-tx-ids))
          (let [new-t (storage/get-t sql)]
            {:t new-t
             :applied? applied?
             :successful-tx-ids successful-tx-ids}))))))

(defn handle-tx-batch!
  ([^js self sender txs t-before]
   (handle-tx-batch! self sender txs t-before nil))
  ([^js self sender txs t-before request-context]
   (let [current-t (t-now self)]
     (cond
       (not (snapshot-upload-finished? self))
       {:type "tx/reject"
        :reason "snapshot upload in progress"
        :retryable true
        :t current-t}

       (or (not (number? t-before)) (neg? t-before))
       {:type "tx/reject"
        :reason "invalid t-before"}

       (not= t-before current-t)
       {:type "tx/reject"
        :reason "stale"
        :t current-t}

       :else
       (if (seq txs)
         (try
           (maybe-collect-index-rows! self current-t)
           (let [{:keys [t applied?]} (apply-tx! self txs request-context)
                 checksum (current-checksum self)
                 page (storage/fetch-tx-page (.-sql self) t-before t)]
             (when applied?
               ;; Broadcast once per processed batch after tx-log/checksum settle.
               (ws/broadcast! self sender {:type "changed" :t t}))
             (cond-> {:type "tx/batch/ok"
                      :t-before t-before
                      :t t
                      ;; Keep the acceptance position on the ACK. A client that
                      ;; needs more than one page fetches the journal separately.
                      :txs (if (= t (:t (peek page))) page [])}
               (string? checksum) (assoc :checksum checksum)))
           (catch :default e
             (let [new-t (t-now self)
                   checksum (current-checksum self)
                   {:keys [successful-tx-ids failed-tx-id missing-block-uuids]}
                   (ex-data e)]
               (log/error :db-sync/transact-failed e)
               (when (> new-t current-t)
                 ;; Broadcast once when partial batch writes advanced the graph.
                 (ws/broadcast! self sender {:type "changed" :t new-t}))
               (cond-> {:type "tx/reject"
                        :reason "db transact failed"
                        :retryable (retryable-tx-error? e)
                        :error-detail (str e)
                        :t new-t}
                 (seq successful-tx-ids) (assoc :success-tx-ids successful-tx-ids)
                 failed-tx-id (assoc :failed-tx-id failed-tx-id)
                 (seq missing-block-uuids) (assoc :missing-block-uuids missing-block-uuids)
                 (string? checksum) (assoc :checksum checksum))))
           (finally
             (schedule-asset-cleanup! self (:graph-id request-context))))
         {:type "tx/reject"
          :reason "empty tx data"})))))

(defn- handle-sync-pull
  [^js self request ^js url]
  (let [raw-since (.get (.-searchParams url) "since")
        since (if (some? raw-since) (parse-int raw-since) 0)
        graph-id (graph-id-from-request request)]
    (if (or (and (some? raw-since) (not (number? since))) (neg? since))
      (http/bad-request "invalid since")
      (p/let [ready-for-sync? (<ready-for-sync? self graph-id)]
        (if (and ready-for-sync? (snapshot-upload-finished? self))
          (http/json-response :sync/pull (pull-response self since))
          (http/error-response "graph not ready" 409))))))

(defn- history-query
  [^js url]
  (let [params (.-searchParams url)
        raw-before (.get params "before")
        raw-limit (.get params "limit")
        before (when (some? raw-before) (parse-int raw-before))
        limit (if (some? raw-limit) (parse-int raw-limit) history-default-limit)]
    (when (and (or (nil? raw-before) (and (number? before) (not (neg? before))))
               (number? limit) (pos? limit))
      {:before before
       :limit (min limit history-max-limit)
       :min-created-at (- (common/now-ms) storage/history-retention-ms)})))

(defn- <with-history-admission
  [^js self graph-id f]
  (p/let [ready-for-sync? (<ready-for-sync? self graph-id)]
    (ensure-schema! self)
    (cond
      (not (storage/history-ready? (.-sql self)))
      (http/error-response "Incomplete page history" 503)

      (not (and ready-for-sync? (snapshot-upload-finished? self)))
      (http/error-response "graph not ready" 409)

      :else
      (do
        (storage/prune-history-if-due! (.-sql self) storage/history-retention-ms (common/now-ms))
        (f)))))

(defn- handle-page-history
  [^js self request ^js url]
  (let [graph-id (graph-id-from-request request)
        page-uuid (.get (.-searchParams url) "page")]
    (if-let [{:keys [limit min-created-at] :as query}
             (when (common-util/uuid-string? page-uuid)
               (history-query url))]
      (<with-history-admission
       self graph-id
       (fn []
         (let [sql (.-sql self)
               head (t-now self)
               before (or (:before query) head)
               page-uuid (string/lower-case page-uuid)
               versions (storage/fetch-page-history-versions sql page-uuid before min-created-at limit)
               ;; A full final batch leaves only the baseline for the next request.
               oldest (when (< (count versions) limit)
                        (or (peek versions)
                            (when (< before head)
                              (first (storage/fetch-page-history-versions
                                      sql page-uuid (inc before) min-created-at 1)))))
               baseline-version (when oldest
                                  (storage/fetch-page-baseline-version
                                   sql page-uuid (:t oldest) (storage/history-retention-before sql min-created-at)))]
           (http/json-response :sync/page-history
                               (cond-> {:type "history/page/ok"
                                        :head-version head
                                        :versions versions}
                                 (some? baseline-version)
                                 (assoc :baseline-version baseline-version))))))
      (http/bad-request "invalid page history query"))))

(defn- handle-page-history-projection
  [^js self request ^js url]
  (let [graph-id (graph-id-from-request request)
        params (.-searchParams url)
        page-uuid (.get params "page")
        raw-after (.get params "after")
        raw-limit (.get params "limit")
        after (if (some? raw-after) (parse-int raw-after) 0)
        limit (if (some? raw-limit) (parse-int raw-limit) history-projection-default-limit)]
    (if-not (and (common-util/uuid-string? page-uuid)
                 (number? after)
                 (not (neg? after))
                 (number? limit)
                 (pos? limit))
      (http/bad-request "invalid page history projection query")
      (<with-history-admission
       self graph-id
       (fn []
         (ensure-conn! self)
         (let [conn (.-conn self)
               sql (.-sql self)
               page-uuid (string/lower-case page-uuid)
               page (d/entity @conn [:block/uuid (uuid page-uuid)])
               page-eid (:db/id page)
               head (t-now self)]
           (if (nil? page-eid)
             (http/not-found)
             (let [{:keys [rows has-more next-after]}
                   (storage/fetch-page-projection-page
                    sql page-uuid (min after head) head
                    {:limit (min limit history-projection-max-limit)})]
               (http/json-response :sync/page-history-projection
                                   {:type "history/page-projection/ok"
                                    :rows rows
                                    :retention-before (storage/history-retention-before
                                                       sql (- (common/now-ms) storage/history-retention-ms))
                                    :open-version (storage/open-version sql)
                                    :head-version head
                                    :next-after next-after
                                    :has-more has-more
                                    :page-uuid page-uuid})))))))))

(defn- handle-entity-history-projection
  [^js self request ^js url]
  (let [graph-id (graph-id-from-request request)
        params (.-searchParams url)
        raw-after (.get params "after")
        after (if (some? raw-after) (parse-int raw-after) 0)
        uuids (mapv string/lower-case (array-seq (.getAll params "uuid")))]
    (if-not (and (number? after)
                 (not (neg? after))
                 (<= 1 (count uuids) 128)
                 (every? common-util/uuid-string? uuids))
      (http/bad-request "invalid entity history projection query")
      (<with-history-admission
       self graph-id
       (fn []
         (let [sql (.-sql self)
               head (t-now self)]
           (http/json-response :sync/entity-history-projection
                               {:type "history/entity-projection/ok"
                                :rows (storage/fetch-entity-projection-rows
                                       sql (distinct uuids) (min after head))
                                :retention-before (storage/history-retention-before
                                                   sql (- (common/now-ms) storage/history-retention-ms))
                                :open-version (storage/open-version sql)
                                :head-version head})))))))

(defn- handle-sync-tx-receipts [^js self request ^js url]
  (let [params (.-searchParams url)
        bound (.get params "through")
        through (when (and bound (re-matches #"[0-9]+" bound)) (js/Number bound))
        ids (array-seq (.getAll params "tx-id"))
        graph-id (graph-id-from-request request)]
    (if-not (and (seq graph-id) (js/Number.isSafeInteger through)
                 (<= 1 (count ids) 64) (every? common-util/uuid-string? ids))
      (http/bad-request "invalid journal receipt query")
      (p/let [ready? (<ready-for-sync? self graph-id)]
        (if (and ready? (snapshot-upload-finished? self) (<= through (t-now self)))
          (http/json-response :sync/tx-receipts
                              {:through through
                               :receipts (storage/fetch-tx-receipts (.-sql self) through
                                                                  (distinct (map string/lower-case ids)))})
          (http/error-response "journal position not available" 409))))))

(defn- normalize-diagnostic-block
  [{:keys [block/uuid block/parent block/page block/order] :as block}]
  (cond-> block
    uuid (assoc :block/uuid (str uuid))
    parent (assoc :block/parent (str parent))
    page (assoc :block/page (str page))
    order (assoc :block/order order)))

(defn- checksum-diagnostics-response
  [^js self]
  (ensure-conn! self)
  (-> (sync-checksum/recompute-checksum-diagnostics @(.-conn self))
      (update :blocks (fn [blocks]
                        (mapv normalize-diagnostic-block blocks)))))

(defn- handle-checksum-verify [^js self request]
  (p/let [body (p/catch (common/read-json request) (fn [_] nil))
          {:keys [t checksum server-checksum]} (js->clj body :keywordize-keys true)]
    (if-not (and (js/Number.isSafeInteger t) (not (neg? t))
                 (sync-checksum/valid-checksum? checksum)
                 (sync-checksum/valid-checksum? server-checksum))
      (http/bad-request "invalid checksum report")
      (p/let [ready? (<ready-for-sync? self (graph-id-from-request request))
              server (string/lower-case server-checksum)
              current? #(and (not (.-admin-reset-task self))
                             (snapshot-upload-finished? self)
                             (= t (t-now self)))]
        (if-not (and ready? (current?) (= server (some-> (current-checksum self) string/lower-case)))
          (http/error-response "stale checksum report" 409)
          (p/let [verified? (or (= server (string/lower-case checksum))
                                (<verify-reported-mismatch! self))]
            (if (and verified? (current?))
              (http/json-response nil {:t t :checksum (current-checksum self)})
              (http/error-response "graph changed during checksum verification" 409))))))))

(defn- handle-sync-checksum-diagnostics
  [^js self request]
  (let [graph-id (graph-id-from-request request)]
    (if (not (seq graph-id))
      (http/bad-request "missing graph id")
      (p/let [ready-for-sync? (<ready-for-sync? self graph-id)]
        (if-not ready-for-sync?
          (http/error-response "graph not ready" 409)
          (http/json-response :sync/checksum-diagnostics
                              (checksum-diagnostics-response self)))))))

(defn- handle-sync-snapshot-stream
  [^js self request]
  (let [graph-id (graph-id-from-request request)]
    (if-not (seq graph-id)
      (http/bad-request "missing graph id")
      (p/let [ready? (<ready-for-sync? self graph-id)]
        (if-not ready?
          (http/error-response "graph not ready" 409)
          ;; The digest, journal head and pinned index are read in one turn.
          (let [t (t-now self)
                _ (maybe-collect-index-rows! self t)
                checksum (current-checksum self)
                {:keys [metadata-rows node-addresses] :as snapshot-index} (storage/snapshot-index (.-sql self))
                gzip? (and (snapshot-stream-gzip-enabled? self)
                           (exists? js/CompressionStream))
                stream (cond-> (snapshot-export-stream self snapshot-index)
                         gzip?
                         (maybe-compress-stream))
                row-count (+ (count metadata-rows) (count node-addresses))
                headers (cond-> {"content-type" snapshot-content-type}
                          gzip?
                          (assoc "content-encoding" snapshot-content-encoding)
                          checksum
                          (assoc "x-snapshot-checksum" checksum))]
            ;; CompressionStream already encoded the body. Workers otherwise gzip it again.
            (js/Response. stream
                          #js {:status 200
                               :encodeBody "manual"
                               :headers (js/Object.assign
                                         (clj->js headers)
                                         #js {"x-snapshot-row-count" (str row-count)
                                              "x-snapshot-t" (str t)}
                                         (common/cors-headers))})))))))

(defn- handle-sync-snapshot-download
  [^js self request]
  (let [graph-id (graph-id-from-request request)]
    (cond
      (not (seq graph-id))
      (http/bad-request "missing graph id")

      :else
      (p/let [ready-for-sync? (<ready-for-sync? self graph-id)]
        (if-not ready-for-sync?
          (http/error-response "graph not ready" 409)
          (let [key (str "stream/" graph-id ".snapshot")
                url (snapshot-stream-url request graph-id)
                content-encoding (when (and (snapshot-stream-gzip-enabled? self)
                                            (exists? js/CompressionStream))
                                   snapshot-content-encoding)]
            (http/json-response :sync/snapshot-download
                                (cond-> {:ok true
                                         :t (t-now self)
                                         :key key
                                         :url url}
                                  content-encoding
                                  (assoc :content-encoding content-encoding)))))))))

(defn- <reset-graph-storage!
  [^js self]
  (let [^js state (.-state self)
        ^js storage (.-storage state)
        delete-all (.-deleteAll storage)
        delete-alarm (.-deleteAlarm storage)]
    (doseq [^js ws (.getWebSockets state)]
      (.close ws 1000 "graph deleted"))
    (p/let [_ (when (fn? delete-alarm)
                (.deleteAlarm storage))]
      (if (fn? delete-all)
        (p/let [_ (.deleteAll storage)]
          (set! (.-schema-ready self) false)
          (set! (.-conn self) nil)
          (http/json-response :sync/admin-reset {:ok true}))
        (do
          (common/sql-exec (.-sql self) "drop table if exists kvs")
          (common/sql-exec (.-sql self) "drop table if exists tx_log")
          (storage/drop-history-tables! (.-sql self))
          (common/sql-exec (.-sql self) "drop table if exists sync_meta")
          (storage/init-schema! (.-sql self))
          (set! (.-schema-ready self) true)
          (set! (.-conn self) nil)
          (http/json-response :sync/admin-reset {:ok true}))))))

(defn- handle-sync-admin-reset [^js self]
  (or (.-admin-reset-task self)
      (do
        (set! (.-ws-admitted? self) false)
        (doseq [^js validation [(.-snapshot-checksum-validation self)
                                (.-admission-checksum-validation self)]
                :when validation]
          (.abort validation))
        (let [task (p/do! (<reset-graph-storage! self))]
          (set! (.-admin-reset-task self) task)
          (p/finally task #(set! (.-admin-reset-task self) nil))))))

(defn- handle-sync-tx-batch
  [^js self request]
  (.then (common/read-json request)
         (fn [result]
           (if (nil? result)
             (http/bad-request "missing body")
             (let [body (js->clj result :keywordize-keys true)
                   body (http/coerce-http-request :sync/tx-batch body)
                   graph-id (or (aget self "graph-id") (graph-id-from-request request))]
               (if (nil? body)
                 (http/bad-request "invalid tx")
                 (let [{:keys [client-revision txs t-before]} body
                       t-before (parse-int t-before)]
                   (if (sequential? txs)
                     (p/let [ready-for-sync? (<ready-for-sync? self graph-id)]
                       (if-not ready-for-sync?
                         (http/error-response "graph not ready" 409)
                         (http/json-response :sync/tx-batch
                                             (handle-tx-batch! self nil txs t-before
                                                               {:graph-id graph-id
                                                                :account (.get (.-headers request) "x-logseq-sync-account")
                                                                :client-revision client-revision}))))
                     (http/bad-request "invalid tx")))))))))

(defn- parse-reset-param
  [value]
  (if (nil? value)
    true
    (not (contains? #{"false" "0"} value))))

(defn- parse-finished-param
  [value]
  (contains? #{"true" "1"} value))

(defn- sqlite-too-big-error?
  [error]
  (let [message (-> (or (ex-message error)
                        (some-> error .-message)
                        (str error))
                    string/lower-case)]
    (or (string/includes? message "sqlite_toobig")
        (string/includes? message "string or blob too big")
        (string/includes? message "statement too long"))))

(defn- <finish-snapshot-upload!
  [^js self graph-id {:keys [checksum receipt]} count]
  (let [sql (.-sql self)
        ;; Restore from the final staged rows. A rejected finalization can
        ;; be retried with different rows under the same receipt.
        conn (storage/open-conn sql)
        validation (js/AbortController.)]
    (set! (.-snapshot-checksum-validation self) validation)
    (-> (p/let [computed (sync-checksum/<recompute-checksum @conn (.-signal validation))]
          (cond
            (or (nil? computed)
                (.-aborted (.-signal validation))
                (not= "true" (snapshot-upload-phase self)))
            (http/error-response "snapshot publication interrupted" 409)

            (and (seq checksum) (not= (string/lower-case checksum) computed))
            (http/bad-request "snapshot checksum mismatch")

            :else
            (do
              (storage/with-sql-transaction!
                sql
                (fn []
                  (storage/set-initial-checksum! sql computed)
                  (when receipt
                    (storage/set-meta! sql snapshot-upload-receipt-key receipt))
                  (storage/set-meta! sql snapshot-uploading-meta-key "publishing")))
              (set! (.-conn self) conn)
              (p/let [published? (<complete-snapshot-publication! self graph-id)]
                (if published?
                  (http/json-response :sync/snapshot-upload {:ok true :count count})
                  (http/error-response "snapshot publication interrupted" 409))))))
        (p/finally #(set! (.-snapshot-checksum-validation self) nil)))))

(defn- <retry-snapshot-publication!
  [^js self graph-id receipt stream]
  (p/let [_ (read-snapshot-stream! stream
                                   (fn [_]
                                     (throw (ex-info "snapshot publication retry contains rows"
                                                     {:type ::publication-retry-with-rows}))))
          published? (when (and (not (.-admin-reset-task self))
                                (= receipt (storage/get-meta (.-sql self) snapshot-upload-receipt-key)))
                       (case (snapshot-upload-phase self)
                         "publishing" (<complete-snapshot-publication! self graph-id)
                         "false" true
                         false))]
    (if published?
      (http/json-response :sync/snapshot-upload {:ok true :count 0})
      (http/error-response "snapshot publication interrupted" 409))))

(defn- <resume-legacy-upload! [^js self graph-id]
  ;; Earlier workers cleared the uploading marker when importing the first batch.
  (let [sql (.-sql self)
        db (some-> self .-env (aget "DB"))]
    (when (and db
               (nil? (snapshot-upload-phase self))
               (nil? (storage/get-checksum sql))
               (zero? (storage/get-t sql))
               (seq (common/get-sql-rows (common/sql-exec sql "select 1 from kvs limit 1"))))
      (p/let [{:keys [graph-ready-for-use?]} (index/<graph-sync-settings db graph-id)]
        (when (and (false? graph-ready-for-use?)
                   (not (.-admin-reset-task self))
                   (identical? sql (.-sql self))
                   (zero? (storage/get-t sql))
                   (nil? (snapshot-upload-phase self)))
          (storage/set-meta! sql snapshot-uploading-meta-key true))))))

(defn- receive-snapshot-upload!
  [^js self graph-id stream {:keys [reset? finished? checksum encoding receipt attempt]}]
  (p/let [_ (when (and (not reset?) (nil? receipt))
              (<resume-legacy-upload! self graph-id))
          phase (snapshot-upload-phase self)
          sql (.-sql self)
          staging-receipt (storage/get-meta sql snapshot-staging-receipt-key)
          staging-attempt (parse-int (storage/get-meta sql snapshot-staging-attempt-key))]
    (cond
      (.-admin-reset-task self)
      (http/error-response "graph reset in progress" 409)

      (and (not reset?) finished? receipt
           (contains? #{"publishing" "false"} phase)
           (= receipt (storage/get-meta sql snapshot-upload-receipt-key)))
      ;; This receipt already identifies a verified snapshot. The current
      ;; checksum can belong to a newer journal position.
      (<retry-snapshot-publication! self graph-id receipt (maybe-decompress-stream stream encoding))

      (or (= "false" phase) (pos? (storage/get-t sql)))
      (http/error-response "snapshot already published" 409)

      (= "publishing" phase)
      (http/error-response "snapshot publication in progress" 409)

      (and (not reset?) (not= "true" phase))
      (http/error-response "snapshot upload has not started" 409)

      (or (and reset? staging-attempt (or (nil? attempt) (<= attempt staging-attempt)))
          (and (not reset?) (not= staging-receipt receipt)))
      (http/error-response "snapshot upload attempt has changed" 409)

      :else
      (p/let [_ (when reset?
                  (storage/with-sql-transaction!
                    sql
                    (fn []
                      (reset-import! sql)
                      (storage/set-meta! sql snapshot-uploading-meta-key true)
                      (when receipt
                        (storage/set-meta! sql snapshot-staging-receipt-key receipt))
                      (when attempt
                        (storage/set-meta! sql snapshot-staging-attempt-key attempt))))
                  (set! (.-conn self) nil)
                  (<set-graph-ready-for-use! self graph-id false))
              count (import-snapshot-stream! sql (maybe-decompress-stream stream encoding))]
        (cond
          (.-admin-reset-task self)
          (http/error-response "graph reset in progress" 409)

          (not finished?)
          (http/json-response :sync/snapshot-upload {:ok true :count count})

          (not (storage/snapshot-index-complete? sql))
          (http/bad-request "incomplete snapshot index")

          :else
          (<finish-snapshot-upload! self graph-id {:checksum checksum :receipt receipt} count))))))

(defn- snapshot-upload-receipt [^js url]
  (when-let [receipt (.get (.-searchParams url) "receipt")]
    (when (re-matches #"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" receipt)
      receipt)))

(defn- handle-sync-snapshot-upload-status [^js self request url]
  (let [graph-id (graph-id-from-request request)
        receipt (snapshot-upload-receipt url)]
    (p/let [response
            (cond
              (or (not (seq graph-id)) (nil? receipt))
              (http/bad-request "missing or invalid snapshot receipt")

              :else
              (do
                (ensure-schema! self)
                (let [receipt-matches? #(= receipt (storage/get-meta (.-sql self) snapshot-upload-receipt-key))]
                  (if (not (receipt-matches?))
                    (http/not-found)
                    (p/let [ready? (<ready-for-sync? self graph-id)]
                      (if (and ready? (= "false" (snapshot-upload-phase self)) (receipt-matches?))
                        (http/json-response nil {:receipt receipt})
                        (http/error-response "graph not ready" 409)))))))]
      (.set (.-headers response) "cache-control" "no-store")
      response)))

(defn- handle-sync-snapshot-upload
  [^js self request url]
  (let [graph-id (graph-id-from-request request)
        reset-param (.get (.-searchParams url) "reset")
        reset? (parse-reset-param reset-param)
        finished-param (.get (.-searchParams url) "finished")
        finished? (parse-finished-param finished-param)
        checksum-param (.get (.-searchParams url) "checksum")
        req-encoding (.get (.-headers request) "content-encoding")
        receipt (snapshot-upload-receipt url)
        attempt-param (.get (.-searchParams url) "attempt")
        attempt (when (and attempt-param (re-matches #"[1-9][0-9]*" attempt-param))
                  (let [value (js/Number attempt-param)]
                    (when (js/Number.isSafeInteger value) value)))]
    (cond
      (not (seq graph-id))
      (http/bad-request "missing graph id")

      (nil? (.-body request))
      (http/bad-request "missing body")

      (and (.has (.-searchParams url) "receipt") (nil? receipt))
      (http/bad-request "invalid snapshot receipt")

      (and attempt-param (not (and attempt receipt reset?)))
      (http/bad-request "invalid snapshot staging attempt")

      :else
      (let [stream (.-body request)
            encoding (or req-encoding "")]
        (if (and (= encoding snapshot-content-encoding)
                 (not (exists? js/DecompressionStream)))
          (http/error-response "gzip not supported" 500)
          (.catch
           (js/Promise.resolve
            (with-snapshot-upload-request
             self
             (http/error-response "snapshot upload request in progress" 409)
             #(receive-snapshot-upload! self graph-id stream
                                        {:reset? reset? :finished? finished?
                                         :checksum checksum-param :encoding encoding
                                         :receipt receipt :attempt attempt})))
           (fn [error]
             (cond
               (= ::publication-retry-with-rows (:type (ex-data error)))
               (http/error-response "snapshot publication retry contains rows" 409)

               (= ::snapshot/frame-too-large (:type (ex-data error)))
               (http/error-response "snapshot frame too large" 413)

               (sqlite-too-big-error? error)
               (http/error-response "snapshot row too large" 413)

               :else
               (throw error)))))))))

(defn handle [{:keys [^js self request url route]}]
  (case (:handler route)
    :sync/health
    (http/json-response :sync/health {:ok true})

    :sync/pull
    (handle-sync-pull self request url)

    :sync/page-history
    (handle-page-history self request url)

    :sync/page-history-projection
    (handle-page-history-projection self request url)

    :sync/entity-history-projection
    (handle-entity-history-projection self request url)

    :sync/checksum-verify
    (handle-checksum-verify self request)

    :sync/checksum-diagnostics
    (handle-sync-checksum-diagnostics self request)

    :sync/snapshot-stream
    (handle-sync-snapshot-stream self request)

    :sync/snapshot-download
    (handle-sync-snapshot-download self request)

    :sync/admin-reset
    (handle-sync-admin-reset self)

    :sync/tx-batch
    (handle-sync-tx-batch self request)

    :sync/tx-receipts
    (handle-sync-tx-receipts self request url)

    :sync/snapshot-upload
    (handle-sync-snapshot-upload self request url)

    :sync/snapshot-upload-status
    (handle-sync-snapshot-upload-status self request url)

    (http/not-found)))

(defn- strip-sync-prefix [path]
  (if (string/starts-with? path "/sync/")
    (let [rest-path (subs path (count "/sync/"))
          slash-idx (string/index-of rest-path "/")]
      (if (neg? slash-idx)
        "/"
        (subs rest-path slash-idx)))
    path))

(defn handle-http [^js self request]
  (letfn [(with-cors-error [resp]
            (if (or (p/promise? resp) (instance? js/Promise resp))
              (.catch (js/Promise.resolve resp)
                       (fn [e]
                         (log/error :db-sync/http-error {:error e})
                         (common/json-response
                         {:error "server error"}
                          500)))
              resp))]
    (try
      (let [url (js/URL. (.-url request))
            raw-path (.-pathname url)
            path (strip-sync-prefix raw-path)
            method (.-method request)]
        (with-cors-error
          (cond
            (= method "OPTIONS")
            (common/options-response)

            :else
            (if-let [route (or (sync-routes/match-route method path)
                               (semantic-routes/match-internal method path))]
              (if (string/starts-with? path "/semantic/")
                (handle-semantic-request self {:self self :request request :url url :route route})
              (handle {:self self
                       :request request
                       :url url
                       :route route}))
              (http/not-found)))))
      (catch :default e
        (log/error :db-sync/http-error {:error e})
        (common/json-response
         {:error "server error"}
         500)))))
