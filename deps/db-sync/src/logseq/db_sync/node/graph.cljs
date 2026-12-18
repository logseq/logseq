(ns logseq.db-sync.node.graph
  (:require ["fs" :as fs]
            ["path" :as node-path]
            [logseq.db-sync.node.storage :as storage]))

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
    (when-let [close (.-close sql)]
      (close))))

(defn delete-graph!
  [registry deps graph-id]
  (when-let [^js ctx (get @registry graph-id)]
    (close-graph-context! ctx)
    (swap! registry dissoc graph-id))
  (let [data-dir (get-in deps [:config :data-dir])]
    (when-not (re-matches #"[a-zA-Z0-9_-]+" graph-id)
      (throw (ex-info "Invalid graph directory" {:graph-id graph-id})))
    (storage/delete-graph-db! data-dir graph-id)
    (.rm (.-promises fs) (node-path/join data-dir "assets" graph-id)
         #js {:recursive true :force true})))

(defn close-graphs! [registry]
  (doseq [[_ ^js ctx] @registry]
    (close-graph-context! ctx)))
