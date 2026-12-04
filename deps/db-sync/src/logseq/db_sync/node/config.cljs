(ns logseq.db-sync.node.config
  (:require [clojure.string :as string]))

(defn- env-value [^js env k]
  (let [v (aget env k)]
    (when (seq v) v)))

(defn- parse-int [v default]
  (let [n (js/parseInt v 10)]
    (if (js/isNaN n) default n)))

(defn config-from-env []
  (let [env (.-env js/process)]
    {:port (when-let [v (env-value env "DB_SYNC_PORT")] (parse-int v 8080))
     :host (env-value env "DB_SYNC_HOST")
     :base-url (env-value env "DB_SYNC_BASE_URL")
     :data-dir (or (env-value env "DB_SYNC_DATA_DIR") "data/db-sync")
     :storage-driver (or (env-value env "DB_SYNC_STORAGE_DRIVER") "sqlite")
     :assets-driver (or (env-value env "DB_SYNC_ASSETS_DRIVER") "filesystem")
     :log-level (or (env-value env "DB_SYNC_LOG_LEVEL") "info")
     :asset-link-secret (env-value env "ASSET_LINK_SECRET")
     :cognito-issuer (env-value env "COGNITO_ISSUER")
     :cognito-client-id (env-value env "COGNITO_CLIENT_ID")
     :cognito-jwks-url (env-value env "COGNITO_JWKS_URL")}))

(def ^:private allowed-config-keys
  [:port :host :base-url :data-dir :storage-driver :assets-driver :log-level :asset-link-secret
   :cognito-issuer :cognito-client-id :cognito-jwks-url])

(defn normalize-config [overrides]
  (let [defaults {:port 8080
                  :data-dir "data/db-sync"
                  :storage-driver "sqlite"
                  :assets-driver "filesystem"
                  :log-level "info"}
        ;; an unset env var is nil in config-from-env: drop it, or merge
        ;; replaces the default with nil (no DB_SYNC_PORT gave a random port)
        merged (merge defaults (into {} (remove (comp nil? val)) (config-from-env)) overrides)
        storage-driver (string/lower-case (:storage-driver merged))
        assets-driver (string/lower-case (:assets-driver merged))]
    (when-not (#{"sqlite"} storage-driver)
      (throw (js/Error. (str "unsupported storage driver: " storage-driver))))
    (when-not (#{"filesystem"} assets-driver)
      (throw (js/Error. (str "unsupported assets driver: " assets-driver))))
    (-> merged
        (select-keys allowed-config-keys)
        (assoc :storage-driver storage-driver
               :assets-driver assets-driver))))
