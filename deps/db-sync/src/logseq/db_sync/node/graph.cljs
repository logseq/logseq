(ns logseq.db-sync.node.graph
  (:require ["fs" :as fs]
            ["path" :as node-path]
            [lambdaisland.glogi :as log]
            [logseq.db-sync.node.storage :as storage]
            [promesa.core :as p]))

(defn- make-state []
  (let [sockets (atom #{})]
    #js {:getWebSockets (fn [] (to-array @sockets))
         :addWebSocket (fn [ws] (swap! sockets conj ws))
         :removeWebSocket (fn [ws] (swap! sockets disj ws))}))

(defn- env-object [cfg index-db assets-bucket]
  (let [allow-unverified-jwt-claims (some-> js/process .-env (aget "DB_SYNC_ALLOW_UNVERIFIED_JWT_CLAIMS"))
        env (doto (js-obj)
              (aset "DB" index-db)
              (aset "LOGSEQ_SYNC_ASSETS" assets-bucket)
              (aset "ASSET_LINK_SECRET" (:asset-link-secret cfg))
              ;; Keep node-adapter snapshot stream uncompressed.
              (aset "DB_SYNC_SNAPSHOT_STREAM_GZIP" "false")
              (aset "COGNITO_ISSUER" (:cognito-issuer cfg))
              (aset "COGNITO_CLIENT_ID" (:cognito-client-id cfg))
              (aset "COGNITO_JWKS_URL" (:cognito-jwks-url cfg)))]
    (when (some? allow-unverified-jwt-claims)
      (aset env "DB_SYNC_ALLOW_UNVERIFIED_JWT_CLAIMS" allow-unverified-jwt-claims))
    env))

(defn graph-context
  [{:keys [config index-db assets-bucket]} graph-id]
  (let [{:keys [sql]} (storage/open-graph-db (:data-dir config) graph-id)
        state (make-state)
        env (env-object config index-db assets-bucket)]
    #js {:state state
         :graph-id graph-id
         :env env
         :sql sql
         :conn nil
         :schema-ready false}))

(defn get-or-create-graph
  [registry deps graph-id]
  (or (get @registry graph-id)
      (let [ctx (graph-context deps graph-id)]
        (swap! registry assoc graph-id ctx)
        ctx)))

(defn- close-graph-context!
  [^js ctx]
  (when-let [^js sql (.-sql ctx)]
    (doseq [^js validation [(.-snapshot-checksum-validation ctx)
                            (.-admission-checksum-validation ctx)]
            :when validation]
      (.abort validation))
    (set! (.-conn ctx) nil)
    (set! (.-sql ctx) nil)
    (doseq [^js socket (.getWebSockets (.-state ctx))]
      (.close socket 1001 "graph closed"))
    (when-let [close (.-close sql)]
      (close))))

(defn- remove-retired-dir! [dir]
  (-> (.rm (.-promises fs) dir #js {:recursive true :force true :maxRetries 3})
      (p/catch (fn [error]
                 (log/error :db-sync/asset-delete-failed {:error error})
                 (.unref (js/setTimeout #(remove-retired-dir! dir) 60000))))))

(defn resume-asset-cleanup! [data-dir]
  (let [root (node-path/join data-dir "assets")]
    (doseq [entry (.readdirSync fs root)
            :when (re-matches #"\.deleted-[0-9a-f-]{36}" entry)]
      (remove-retired-dir! (node-path/join root entry)))))

(defn delete-graph!
  [registry deps graph-id]
  (when-let [^js ctx (get @registry graph-id)]
    (close-graph-context! ctx)
    (swap! registry dissoc graph-id))
  (let [data-dir (get-in deps [:config :data-dir])]
    (when-not (re-matches #"[a-zA-Z0-9_-]+" graph-id)
      (throw (ex-info "Invalid graph directory" {:graph-id graph-id})))
    (storage/delete-graph-db! data-dir graph-id)
    ;; Rename on the same mount. The retired directory is also the retry record.
    (let [root (node-path/join data-dir "assets")
          retired (node-path/join root (str ".deleted-" (random-uuid)))]
      (-> (.rename (.-promises fs) (node-path/join root graph-id) retired)
          (p/then (fn [_]
                    (remove-retired-dir! retired)
                    nil))
          (p/catch (fn [error]
                     (when-not (= "ENOENT" (.-code error))
                       (throw error))))))))

(defn close-graphs! [registry]
  (doseq [[_ ^js ctx] @registry]
    (close-graph-context! ctx)))
