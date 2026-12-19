(ns logseq.db-sync.node.dispatch
  (:require [clojure.string :as string]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.node.graph :as graph]
            [logseq.db-sync.node.routes :as node-routes]
            [logseq.db-sync.platform.core :as platform]
            [logseq.db-sync.worker.handler.assets :as assets-handler]
            [logseq.db-sync.worker.handler.index :as index-handler]
            [logseq.db-sync.worker.dispatch :as worker-dispatch]
            [logseq.db-sync.worker.asset-link :as asset-link]
            [logseq.db-sync.worker.handler.sync :as sync-handler]
            [logseq.db-sync.worker.http :as http]
            [promesa.core :as p]))

(defn- admin-token-valid?
  [request env]
  (let [expected (aget env "DB_SYNC_ADMIN_TOKEN")
        actual (.get (.-headers request) "x-db-sync-admin-token")]
    (and (string? expected)
         (seq expected)
         (= expected actual))))

(defn- internal-sync-tail?
  "Tails that exist only for internal routing and must never be reached
  through the public `/sync/<graph-id>/...` surface."
  [tail]
  (or (= tail "/semantic")
      (string/starts-with? tail "/semantic/")
      (= tail "/internal")
      (string/starts-with? tail "/internal/")
      ;; the graph handler strips one `/sync/<graph-id>` prefix, so a tail that
      ;; is itself a sync path would reach the internal routes above
      (string/starts-with? tail "/sync/")))

(defn handle-node-fetch
  [{:keys [request env registry deps]}]
  (let [url (platform/request-url request)
        path (.-pathname url)
        method (.-method request)
        index-self #js {:env env :d1 (aget env "DB")}]
    (cond
      (= path "/health")
      (http/json-response :worker/health {:ok true})

      ;; Semantic REST API (MCP/code-mode surface) — same dispatch as the worker.
      (or (= path "/openapi.json")
          (string/starts-with? path "/api/"))
      (worker-dispatch/handle-worker-fetch request env)

      (or (= path "/graphs")
          (string/starts-with? path "/graphs/"))
      (index-handler/handle-fetch index-self request)

      (string/starts-with? path "/e2ee")
      (index-handler/handle-fetch index-self request)

      (string/starts-with? path "/assets/")
      (if (= method "OPTIONS")
        (assets-handler/handle request env)
        (if-let [{:keys [graph-id]} (assets-handler/parse-asset-path path)]
          (p/let [signed-download? (when (= method "GET") (asset-link/<valid-request? request env))]
            (if (or signed-download? (admin-token-valid? request env))
              (assets-handler/handle request env)
              (p/let [access-resp (worker-dispatch/<non-semantic-access-response request env graph-id)]
                (if (.-ok access-resp)
                  (assets-handler/handle request env)
                  access-resp))))
          (http/bad-request "invalid asset path")))

      (= method "OPTIONS")
      (common/options-response)

      (string/starts-with? path "/sync/")
      (if-let [{:keys [graph-id tail]} (node-routes/parse-sync-path path)]
        (if (seq graph-id)
          (if (= method "OPTIONS")
            (common/options-response)
            (cond
              (internal-sync-tail? tail)
              (http/not-found)

              ;; Graph storage reset is an internal operation; through the
              ;; public path it exists only for the admin token.
              (and (= tail "/admin/reset") (not (admin-token-valid? request env)))
              (http/not-found)

              (admin-token-valid? request env)
              (let [ctx (graph/get-or-create-graph registry deps graph-id)
                    new-url (js/URL. (str (.-origin url) tail (.-search url)))]
                (.set (.-searchParams new-url) "graph-id" graph-id)
                (let [rewritten (platform/request (.toString new-url) request)]
                  (.set (.-headers rewritten) "x-graph-id" graph-id)
                  (sync-handler/handle-http ctx rewritten)))
              :else
              (p/let [access-resp (worker-dispatch/<non-semantic-access-response request env graph-id)]
                (if (.-ok access-resp)
                  (let [ctx (graph/get-or-create-graph registry deps graph-id)
                        new-url (js/URL. (str (.-origin url) tail (.-search url)))]
                    (.set (.-searchParams new-url) "graph-id" graph-id)
                    (let [rewritten (platform/request (.toString new-url) request)]
                      (sync-handler/handle-http ctx rewritten)))
                  access-resp))))
          (http/bad-request "missing graph id"))
        (http/bad-request "missing graph id"))

      :else
      (http/not-found))))
