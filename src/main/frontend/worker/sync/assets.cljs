(ns frontend.worker.sync.assets
  "Asset sync helpers for db sync."
  (:require
   [datascript.core :as d]
   [frontend.common.crypt :as crypt]
   [frontend.worker.platform :as platform]
   [frontend.worker.shared-service :as shared-service]
   [frontend.worker.state :as worker-state]
   [frontend.worker.sync.auth :as sync-auth]
   [frontend.worker.sync.client-op :as client-op]
   [frontend.worker.sync.crypt :as sync-crypt]
   [frontend.worker.sync.large-title :as sync-large-title]
   [lambdaisland.glogi :as log]
   [logseq.common.config :as common-config]
   [logseq.common.util :as common-util]
   [logseq.db :as ldb]
   [promesa.core :as p]))

(defonce *repo->missing-asset-upload-files
  (atom {}))

(defonce ^:private *snapshot-asset-downloads (atom #{}))

(def ^:private remote-asset-download-parallelism 10)

(defn graph-aes-key
  [repo graph-id fail-fast-f]
  (if (sync-crypt/graph-e2ee? repo)
    (p/let [aes-key (sync-crypt/<ensure-graph-aes-key repo graph-id)
            _ (when (nil? aes-key)
                (fail-fast-f :db-sync/missing-field {:repo repo :field :aes-key}))]
      aes-key)
    (p/resolved nil)))

(defn- asset-file-name
  [asset-uuid asset-type]
  (str asset-uuid "." asset-type))

;; shortcut: plugin sandbox assets are recognized from a relative
;; `external-url`, which overloads it with a second meaning. The proper fix is
;; https://github.com/logseq/logseq/pull/14003 (a dedicated `plugin-id`
;; property, needs a schema migration); drop this once that lands.
(def ^:private plugin-sandbox-external-url
  #"^(?:\./)?assets/storages/([A-Za-z0-9_-][A-Za-z0-9._-]*)/([^/\\]+)$")

(defn- plugin-sandbox-file-path
  "Returns `storages/<plugin-id>/<uuid>.<ext>` when the asset's external-url
  points at its own file in a plugin sandbox, else nil. The value arrives over
  sync and becomes part of a write path, so the id must not contain separators
  or start with a dot, and the file name must be the asset's own."
  [asset-ent asset-type]
  (let [file-name (asset-file-name (:block/uuid asset-ent) asset-type)]
    (when-let [[_ plugin-id url-file-name]
               (some->> (:logseq.property.asset/external-url asset-ent)
                        str
                        (re-matches plugin-sandbox-external-url))]
      (when (= file-name url-file-name)
        (str "storages/" plugin-id "/" file-name)))))

(defn asset-file-path
  "Path of the asset's file relative to the graph's assets dir."
  [asset-ent]
  (let [asset-type (:logseq.property.asset/type asset-ent)]
    (or (plugin-sandbox-file-path asset-ent asset-type)
        (asset-file-name (:block/uuid asset-ent) asset-type))))

(defn- ->uint8
  [payload]
  (cond
    (instance? js/Uint8Array payload)
    payload

    (instance? js/ArrayBuffer payload)
    (js/Uint8Array. payload)

    (and (exists? js/ArrayBuffer)
         (.isView js/ArrayBuffer payload))
    (js/Uint8Array. (.-buffer payload) (.-byteOffset payload) (.-byteLength payload))

    (array? payload)
    (js/Uint8Array. payload)

    (sequential? payload)
    (js/Uint8Array. (clj->js payload))

    (and (object? payload)
         (= "Buffer" (aget payload "type"))
         (array? (aget payload "data")))
    (js/Uint8Array. (aget payload "data"))

    :else
    (throw (ex-info "unsupported binary payload"
                    {:payload-type (str (type payload))}))))

(defn- payload-size
  [payload]
  (cond
    (string? payload) (count payload)
    (some? (.-byteLength payload)) (.-byteLength payload)
    (some? (.-length payload)) (.-length payload)
    :else 0))

(defn- notify-asset-progress!
  [repo asset-id direction loaded total]
  (shared-service/broadcast-to-clients!
   :rtc-asset-upload-download-progress
   {:repo repo
    :asset-id asset-id
    :progress {:direction direction
               :loaded loaded
               :total total}}))

(defn- missing-asset-upload-file
  [asset-id asset-type file-path]
  {:asset-id asset-id
   :asset-type asset-type
   :file (str common-config/local-assets-dir "/" file-path)})

(defn- mark-missing-asset-upload-file!
  [repo asset-id asset-type file-path]
  (swap! *repo->missing-asset-upload-files
         update repo
         (fn [files]
           (assoc (or files {})
                  asset-id
                  (missing-asset-upload-file asset-id asset-type file-path))))
  nil)

(defn- clear-missing-asset-upload-file!
  [repo asset-id]
  (swap! *repo->missing-asset-upload-files
         (fn [repo->files]
           (let [files (dissoc (get repo->files repo) asset-id)]
             (if (seq files)
               (assoc repo->files repo files)
               (dissoc repo->files repo)))))
  nil)

(defn get-missing-asset-upload-files
  [repo]
  (->> (vals (get @*repo->missing-asset-upload-files repo))
       (sort-by :file)
       vec))

(defn clear-missing-asset-upload-files!
  [repo]
  (swap! *repo->missing-asset-upload-files dissoc repo)
  nil)

(defn- mark-asset-write-finish!
  [repo asset-id]
  (shared-service/broadcast-to-clients!
   :asset-file-write-finish
   {:repo repo
    :asset-id asset-id
    :ts (common-util/time-ms)}))

(defn- <read-asset-bytes
  [repo file-path]
  (platform/asset-read-bytes! (platform/current) repo file-path))

(defn- <write-asset-bytes!
  [repo asset-id file-path payload]
  (p/let [_ (platform/asset-write-bytes! (platform/current)
                                         repo
                                         file-path
                                         payload)]
    (mark-asset-write-finish! repo asset-id)
    nil))

(defn- checked-upload!
  [^js response allowed-status]
  (when-not (or (.-ok response) (= allowed-status (.-status response)))
    (throw (ex-info "upload-asset failed"
                    {:type :rtc.exception/upload-asset-failed
                     :data {:status (.-status response)}})))
  response)

(defn- <upload-asset-payload!
  [url auth-headers asset-type checksum size payload]
  (letfn [(put! [target headers]
            (js/fetch target (clj->js {:method "PUT" :headers headers :body payload})))
          (proxy! []
            (p/let [resp (put! url (merge auth-headers {"x-amz-meta-checksum" checksum
                                                       "x-amz-meta-type" asset-type}))]
              (checked-upload! resp nil)))
          (control! [action]
            (p/let [resp (js/fetch url
                                      (clj->js {:method "POST"
                                                :headers (assoc auth-headers "content-type" "application/json")
                                                :body (js/JSON.stringify #js {:action action :size size :checksum checksum})}))]
              (checked-upload! resp nil)))]
    (p/let [^js resp (control! "prepare")
            ^js plan (.json resp)]
      (case (.-mode plan)
        "proxy" (proxy!)
        "present" (control! "complete")
        "direct" (p/let [uploaded (put! (.-url plan) (.-headers plan))]
                   (checked-upload! uploaded 412)
                   (control! "complete"))
        (throw (js/Error. "invalid asset upload plan"))))))

(defn upload-remote-asset!
  [repo graph-id asset-uuid asset-type checksum file-path]
  (let [base (sync-auth/http-base-url @worker-state/*db-sync-config)]
    (if (and (seq base) (seq graph-id) (seq asset-type) (seq checksum))
      (-> (p/let [aes-key (graph-aes-key
                           repo graph-id
                           (fn [tag data]
                             (throw (ex-info (name tag) data))) )
                  asset-id (str asset-uuid)
                  put-url (sync-large-title/asset-url base graph-id asset-id asset-type)
                  asset-bytes (->
                               (<read-asset-bytes repo file-path)
                               (p/catch (fn [e]
                                          (log/error :read-asset-failed e)
                                          (mark-missing-asset-upload-file! repo asset-id asset-type file-path)
                                          (throw (ex-info "read-asset failed"
                                                          {:type :rtc.exception/read-asset-failed}
                                                          e)))))
                  _ (clear-missing-asset-upload-file! repo asset-id)
                  size (payload-size asset-bytes)
                  asset-bytes (if aes-key (->uint8 asset-bytes) asset-bytes)
                  payload (if (not aes-key)
                            asset-bytes
                            (p/let [encrypted-bytes (crypt/<encrypt-uint8array aes-key asset-bytes)]
                              (ldb/write-transit-str encrypted-bytes)))
                  total (payload-size payload)
                  _ (notify-asset-progress! repo asset-id :upload 0 total)
                  headers (sync-auth/auth-headers (worker-state/get-id-token))
                  _ (<upload-asset-payload! put-url headers asset-type checksum size payload)
                  _ (notify-asset-progress! repo asset-id :upload total total)]
            nil)
          (p/catch
           (fn [e]
             (if (contains? #{:rtc.exception/read-asset-failed
                              :rtc.exception/upload-asset-failed}
                            (:type (ex-data e)))
               (p/rejected e)
               (p/rejected (ex-info "upload-asset failed"
                                    {:type :rtc.exception/upload-asset-failed}
                                    e))))))
      (p/rejected (ex-info "missing asset upload info"
                           {:repo repo
                            :asset-uuid asset-uuid
                            :asset-type asset-type
                            :checksum checksum
                            :base base
                            :graph-id graph-id})))))

(defn- drop-asset-op!
  [repo asset-uuid reason data current-client-f broadcast-rtc-state!-f]
  (log/warn :db-sync/drop-asset-op
            (merge data
                   {:repo repo
                    :asset-uuid asset-uuid
                    :reason reason}))
  (clear-missing-asset-upload-file! repo (str asset-uuid))
  (client-op/remove-asset-op repo asset-uuid)
  (when-let [client (current-client-f repo)]
    (broadcast-rtc-state!-f client))
  (p/resolved nil))

(defn process-asset-op!
  [repo graph-id asset-op {:keys [current-client-f broadcast-rtc-state!-f fail-fast-f]}]
  (let [asset-uuid (:block/uuid asset-op)
        op-type (cond
                  (contains? asset-op :update-asset) :update-asset
                  (contains? asset-op :remove-asset) :remove-asset
                  :else :unknown)]
    (when-not asset-uuid
      (fail-fast-f :db-sync/missing-field {:repo repo :field :asset-uuid :op op-type}))
    (cond
      (contains? asset-op :update-asset)
      (if-let [conn (worker-state/get-datascript-conn repo)]
        (let [ent (d/entity @conn [:block/uuid asset-uuid])
              asset-type (:logseq.property.asset/type ent)
              checksum (:logseq.property.asset/checksum ent)
              size (:logseq.property.asset/size ent 0)]
          (cond
            (nil? ent)
            (drop-asset-op! repo asset-uuid :missing-asset-entity {:op :update-asset}
                            current-client-f broadcast-rtc-state!-f)

            (not (seq asset-type))
            (drop-asset-op! repo asset-uuid :missing-asset-type {:op :update-asset}
                            current-client-f broadcast-rtc-state!-f)

            (not (seq checksum))
            (drop-asset-op! repo asset-uuid :missing-checksum
                            {:op :update-asset
                             :asset-type asset-type}
                            current-client-f broadcast-rtc-state!-f)

            (> size common-config/max-asset-size)
            (do
              (log/info :db-sync/asset-too-large {:repo repo
                                                  :asset-uuid asset-uuid
                                                  :size size})
              (clear-missing-asset-upload-file! repo (str asset-uuid))
              (client-op/remove-asset-op repo asset-uuid)
              (when-let [client (current-client-f repo)]
                (broadcast-rtc-state!-f client))
              (p/resolved nil))

            :else
            (-> (upload-remote-asset! repo graph-id asset-uuid asset-type checksum
                                    (asset-file-path ent))
                (p/then (fn [_]
                          (when (d/entity @conn [:block/uuid asset-uuid])
                            (ldb/transact!
                             conn
                             [{:block/uuid asset-uuid
                               :logseq.property.asset/remote-metadata {:checksum checksum :type asset-type}}]
                             {:persist-op? true}))
                          (client-op/remove-asset-op repo asset-uuid)
                          (when-let [client (current-client-f repo)]
                            (broadcast-rtc-state!-f client))))
                (p/catch (fn [e]
                           (case (:type (ex-data e))
                            :rtc.exception/read-asset-failed
                             (when-let [client (current-client-f repo)]
                               (broadcast-rtc-state!-f client))

                             :rtc.exception/upload-asset-failed
                             nil

                             (log/error :db-sync/asset-upload-failed
                                        {:repo repo
                                         :asset-uuid asset-uuid
                                         :error e})))))))
        (fail-fast-f :db-sync/missing-db {:repo repo :op :process-asset-op}))

      (contains? asset-op :remove-asset)
      (do
        (clear-missing-asset-upload-file! repo (str asset-uuid))
        (-> (client-op/remove-asset-op repo asset-uuid)
            (p/then (fn [_]
                      (when-let [client (current-client-f repo)]
                        (broadcast-rtc-state!-f client))))
            (p/catch (fn [e]
                       (log/error :db-sync/asset-delete-failed
                                  {:repo repo
                                   :asset-uuid asset-uuid
                                   :error e})))))

      :else
      (p/resolved nil))))

(defn process-asset-ops!
  [repo client {:keys [current-client-f broadcast-rtc-state!-f fail-fast-f]}]
  (let [graph-id (:graph-id client)
        asset-ops (not-empty (client-op/get-all-asset-ops repo))
        parallelism 10]
    (if (and (seq graph-id) asset-ops)
      (let [queue (atom (vec asset-ops))
            pop-queue! (fn []
                         (let [selected (atom nil)]
                           (swap! queue
                                  (fn [q]
                                    (if (seq q)
                                      (do
                                        (reset! selected (first q))
                                        (subvec q 1))
                                      q)))
                           @selected))
            worker (fn worker []
                     (if-let [asset-op (pop-queue!)]
                       (-> (p/let [_ (process-asset-op! repo graph-id asset-op
                                                        {:current-client-f current-client-f
                                                         :broadcast-rtc-state!-f broadcast-rtc-state!-f
                                                         :fail-fast-f fail-fast-f})]
                             (worker))
                           (p/catch (fn [e]
                                      (log/error :db-sync/process-asset-op-loop-failed
                                                 {:repo repo
                                                  :asset-op asset-op
                                                  :error e}))))
                       (p/resolved nil)))]
        (p/all (mapv (fn [_] (worker))
                     (range (min parallelism (count asset-ops))))))
      (p/resolved nil))))

(defn enqueue-asset-task!
  [client task]
  (when-let [queue (:asset-queue client)]
    (swap! queue
           (fn [prev]
             (-> (or prev (p/resolved nil))
                 ;; Keep queue alive even if one asset task fails.
                 (p/catch (fn [_] nil))
                 (p/then (fn [_] (task))))))))

(defn enqueue-asset-sync!
  [repo client {:keys [enqueue-asset-task-f current-client-f broadcast-rtc-state!-f fail-fast-f]}]
  (enqueue-asset-task-f
   client
   #(process-asset-ops!
     repo client
     {:current-client-f current-client-f
      :broadcast-rtc-state!-f broadcast-rtc-state!-f
      :fail-fast-f fail-fast-f})))

(defn- parse-content-length
  [^js resp]
  (when-let [content-length (some-> (.-headers resp) (.get "content-length"))]
    (let [length (js/parseInt content-length 10)]
      (when (not (js/isNaN length))
        length))))

(defn download-remote-asset!
  [repo graph-id asset-uuid asset-type file-path]
  (let [base (sync-auth/http-base-url @worker-state/*db-sync-config)
        asset-id (str asset-uuid)]
    (if (and (seq base) (seq graph-id) (seq asset-type))
      (-> (p/let [aes-key (graph-aes-key
                           repo graph-id
                           (fn [tag data]
                             (throw (ex-info (name tag) data))))
                  get-url (sync-large-title/asset-url base graph-id asset-id asset-type)
                  headers (sync-auth/auth-headers (worker-state/get-id-token))
                  request-opts (cond-> {:method "GET"}
                                 (seq headers) (assoc :headers headers))
                  ^js resp (js/fetch get-url
                                     (clj->js request-opts))
                  status (.-status resp)
                  _ (when-not (.-ok resp)
                      (throw (ex-info "download asset failed"
                                      {:type :rtc.exception/download-asset-failed
                                       :data {:status status}})))
                  ;; In-flight total may be encoded wire size; completion uses decoded size.
                  total (or (parse-content-length resp) 0)
                  _ (notify-asset-progress! repo asset-id :download 0 total)
                  body (.arrayBuffer resp)
                  body-size (.-byteLength body)
                  asset-file
                  (if (not aes-key)
                    body
                    (let [asset-file-untransited (ldb/read-transit-str (.decode (js/TextDecoder.) body))]
                      (crypt/<decrypt-uint8array aes-key asset-file-untransited)))
                  _ (<write-asset-bytes! repo asset-id file-path asset-file)]
            (notify-asset-progress! repo asset-id :download body-size body-size))
          (p/catch
           (fn [e]
             (notify-asset-progress! repo asset-id :download 0 0)
             (if (= :rtc.exception/download-asset-failed (:type (ex-data e)))
               (p/rejected e)
               (p/rejected (ex-info "download asset failed"
                                    {:type :rtc.exception/download-asset-failed}
                                    e))))))
      (p/rejected (ex-info "missing asset download info"
                           {:repo repo
                            :asset-uuid asset-uuid
                            :asset-type asset-type
                            :base base
                            :graph-id graph-id})))))

(defn log-request-asset-download-failed!
  [repo asset-uuid error]
  (log/error :db-sync/request-asset-download-failed
             {:repo repo
              :asset-uuid asset-uuid
              :error error}))

(defn request-asset-download!
  [repo asset-uuid {:keys [current-client-f enqueue-asset-task-f broadcast-rtc-state!-f]}]
  (when-let [client (current-client-f repo)]
    (when-let [graph-id (:graph-id client)]
      (some-> (enqueue-asset-task-f
               client
               #(when-let [conn (worker-state/get-datascript-conn repo)]
                  (when-let [ent (d/entity @conn [:block/uuid asset-uuid])]
                    (let [asset-type (:logseq.property.asset/type ent)
                          should-download? (and (seq asset-type)
                                                (:logseq.property.asset/remote-metadata ent))
                          file-path (when should-download? (asset-file-path ent))]
                      (p/let [meta (when should-download?
                                     (platform/asset-stat (platform/current)
                                                          repo
                                                          file-path))
                              missing-local? (and should-download? (nil? meta))
                              _ (when missing-local?
                                  (download-remote-asset! repo graph-id asset-uuid asset-type file-path))
                              _ (when missing-local?
                                  (client-op/remove-asset-op repo asset-uuid))
                              _ (when missing-local?
                                  (broadcast-rtc-state!-f client))]
                        nil)))))
              (p/catch (fn [error]
                         (log-request-asset-download-failed! repo asset-uuid error)
                         (throw error)))))))

(defn- remote-asset-download-candidates
  [db]
  (->> (d/q '[:find ?e ?asset-uuid ?asset-type
              :where
              [?asset-class :db/ident :logseq.class/Asset]
              [?e :block/tags ?asset-class]
              [?e :block/uuid ?asset-uuid]
              [?e :logseq.property.asset/type ?asset-type]
              [?e :logseq.property.asset/remote-metadata]]
            db)
       (keep (fn [[e asset-uuid asset-type]]
               (let [ent (d/entity db e)]
                 (when (or (not (seq (some-> (:logseq.property.asset/external-url ent) str)))
                           (plugin-sandbox-file-path ent asset-type))
                   {:asset-uuid asset-uuid
                    :asset-type asset-type
                    :file-path (asset-file-path ent)}))))
       (sort-by (comp str :asset-uuid))))

(defn- <download-remote-assets-if-missing!
  [repo graph-id candidates parallelism]
  (let [candidates (->> candidates
                        (filter (fn [{:keys [asset-uuid asset-type]}]
                                  (and asset-uuid (seq asset-type))))
                        distinct
                        (sort-by (juxt (comp str :asset-uuid) :asset-type)))
        current-platform (platform/current)
        queue (atom (vec candidates))
        result (atom {:total (count candidates)
                      :downloaded 0
                      :skipped-existing 0
                      :failed 0})
        pop-queue! (fn []
                     (let [selected (atom nil)]
                       (swap! queue
                              (fn [q]
                                (if (seq q)
                                  (do
                                    (reset! selected (first q))
                                    (subvec q 1))
                                  q)))
                       @selected))
        worker (fn worker []
                 (if-let [{:keys [asset-uuid asset-type file-path]} (pop-queue!)]
                   (-> (p/let [meta (platform/asset-stat current-platform repo file-path)
                               _ (if meta
                                   (do
                                     (swap! result update :skipped-existing inc)
                                     nil)
                                   (p/let [_ (download-remote-asset! repo graph-id asset-uuid asset-type file-path)]
                                     (swap! result update :downloaded inc)))]
                         nil)
                       (p/catch (fn [e]
                                  (swap! result update :failed inc)
                                  (log-request-asset-download-failed! repo asset-uuid e)
                                  nil))
                       (p/then (fn [_]
                                 (p/let [_ (p/delay 0)]
                                   (worker)))))
                   (p/resolved nil)))]
    (p/let [_ (p/all (mapv (fn [_] (worker))
                           (range (min parallelism (count candidates)))))]
      @result)))

(defn download-remote-assets-if-missing!
  [repo graph-id candidates]
  (<download-remote-assets-if-missing! repo graph-id candidates remote-asset-download-parallelism))

(defn remote-asset-download-candidates-in-tx
  [db tx-data]
  (->> tx-data
       (keep (fn [d]
               (when (and (= (:a d) :logseq.property.asset/remote-metadata) (:added d))
                 (when-let [asset (d/entity db (:e d))]
                   {:asset-uuid (:block/uuid asset)
                    :asset-type (:logseq.property.asset/type asset)
                    :file-path (asset-file-path asset)}))))
       distinct))

(defn download-missing-remote-assets!
  [repo graph-id]
  (if-let [conn (worker-state/get-datascript-conn repo)]
    (<download-remote-assets-if-missing!
     repo graph-id (remote-asset-download-candidates @conn) 1)
    (p/rejected (ex-info "datascript connection not found"
                         {:repo repo
                          :graph-id graph-id}))))

(defn resume-pending-snapshot-assets!
  [repo graph-id]
  (let [download [repo graph-id]]
    (when (and (= :electron (get-in (platform/current) [:env :owner-source]))
               (seq graph-id)
               (= graph-id (client-op/get-pending-snapshot-assets repo))
               (not (contains? @*snapshot-asset-downloads download)))
      (swap! *snapshot-asset-downloads conj download)
      ;; Worker shutdown can drain active writes without waiting for the transfer.
      (-> (p/let [_ (p/delay 0)
                  {:keys [failed]} (download-missing-remote-assets! repo graph-id)]
            (when (zero? failed)
              (client-op/clear-pending-snapshot-assets! repo graph-id)))
          (p/catch (fn [error]
                     (log/warn :db-sync/background-asset-download-failed
                               {:repo repo :error error})))
          (p/finally #(swap! *snapshot-asset-downloads disj download)))))
  nil)
