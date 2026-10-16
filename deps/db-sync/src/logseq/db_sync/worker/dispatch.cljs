(ns logseq.db-sync.worker.dispatch
  (:require [clojure.string :as string]
            [lambdaisland.glogi :as log]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.index :as index]
            [logseq.db-sync.platform.core :as platform]
            [logseq.db-sync.worker.auth :as auth]
            [logseq.db-sync.worker.asset-link :as asset-link]
            [logseq.db-sync.worker.handler.assets :as assets-handler]
            [logseq.db-sync.worker.handler.discussion-push :as discussion-push]
            [logseq.db-sync.worker.handler.e2ee :as e2ee-handler]
            [logseq.db-sync.worker.handler.index :as index-handler]
            [logseq.db-sync.worker.handler.personal-access-token :as pat-handler]
            [logseq.db-sync.worker.http :as http]
            [logseq.db-sync.worker.routes.semantic :as semantic-routes]
            [promesa.core :as p]))

(defn- admin-token-valid?
  [request ^js env]
  (let [expected (aget env "DB_SYNC_ADMIN_TOKEN")
        actual (.get (.-headers request) "x-db-sync-admin-token")]
    (and (string? expected)
         (seq expected)
         (= expected actual))))

(defn- internal-sync-tail?
  "Tails that exist only for DO-internal calls (`/semantic` internal routing,
  `/internal/*` maintenance routes) and must never be reached through the
  public `/sync/<graph-id>/...` surface."
  [tail]
  (or (= tail "/semantic")
      (string/starts-with? tail "/semantic/")
      (= tail "/internal")
      (string/starts-with? tail "/internal/")
      ;; the Durable Object strips one `/sync/<graph-id>` prefix, so a tail that
      ;; is itself a sync path would reach the internal routes above
      (string/starts-with? tail "/sync/")))

(defn <non-semantic-access-response
  "Access check for the native sync surface (`/sync`, `/assets`). Tokens granted
  to third-party OAuth clients are confined to the semantic API; they are
  rejected here before any graph access lookup. The check reads the token's
  claims without verification, which is safe because it only rejects: a
  payload forged to hide its scope or client id fails the signature
  verification inside `graph-access-response` anyway."
  [request env graph-id]
  (if (auth/third-party-oauth-token? (auth/unsafe-jwt-claims (auth/token-from-request request)) env)
    (p/resolved (http/error-response "insufficient scope" 403))
    (index-handler/graph-access-response request env graph-id)))

(defn- forward-sync-request
  [request ^js env graph-id ^js new-url]
  (let [^js namespace (.-LOGSEQ_SYNC_DO env)
        do-id (.idFromName namespace graph-id)
        stub (.get namespace do-id)]
    (if (common/upgrade-request? request)
      (let [forwarded (platform/request (.-url request) request)]
        (.set (.-headers forwarded) "x-graph-id" graph-id)
        (.fetch stub forwarded))
      (do
        (.set (.-searchParams new-url) "graph-id" graph-id)
        (let [rewritten (platform/request (.toString new-url) request)
              headers (.-headers rewritten)
              actor (some-> request auth/token-from-request auth/unsafe-jwt-claims (aget "sub"))]
          (.set headers "x-graph-id" graph-id)
          (.delete headers "x-logseq-sync-account")
          (when (string? actor)
            (.set headers "x-logseq-sync-account" actor))
          (.fetch stub rewritten))))))

(defn- scopes [claims]
  (-> (or (some-> claims (aget "scope")) "")
      (string/split #"\s+")
      set))

(defn- rate-limit-subject
  [claims]
  (or (aget claims "pat_id")
      (aget claims "sub")))

(defn- forward-semantic-request [request ^js env {:keys [internal-path path-params]} ^js url e2ee? claims]
  (let [graph-id (:graph-id path-params)
        path (reduce-kv (fn [result k value]
                          (string/replace result (str ":" (name k)) value))
                        internal-path
                        path-params)
        target (js/URL. (str (.-origin url) path (.-search url)))]
    (.set (.-searchParams target) "graph-id" graph-id)
    ;; The graph DB's :logseq.kv/graph-rtc-e2ee? is only set at RTC upload; the
    ;; index flag is authoritative, so pass it down for DO-side write gating.
    ;; The flag is always explicit: the DO-side write gate must never fall back
    ;; to a client-supplied `graph-e2ee` parameter.
    (.set (.-searchParams target) "graph-e2ee" (if e2ee? "true" "false"))
    (let [forwarded (platform/request (.-url request) request)
          actor #js {"sub" (aget claims "sub")
                     "cognito:username" (or (aget claims "cognito:username") "")
                     "email" (or (aget claims "email") "")}]
      ;; Overwrite caller-supplied identity before crossing the internal DO boundary.
      (.set (.-headers forwarded) "x-logseq-sync-actor"
            (js/encodeURIComponent (js/JSON.stringify actor)))
      (forward-sync-request forwarded env graph-id target))))

(defn- rate-limit-response []
  (js/Response. (js/JSON.stringify #js {:error "rate limit exceeded"})
                #js {:status 429
                     :headers #js {"content-type" "application/json"
                                   "retry-after" "60"}}))

(defn- semantic-limit [^js url]
  (let [raw (.get (.-searchParams url) "limit")
        parsed (when raw (js/parseInt raw 10))]
    (cond
      (nil? raw) 50
      (or (js/isNaN parsed) (not (pos? parsed))) nil
      :else (min parsed 200))))

(defn- handle-semantic-graphs-list [^js env ^js url claims operation]
  (let [limit (semantic-limit url)
        cursor (.get (.-searchParams url) "cursor")
        name (.get (.-searchParams url) "name")
        pat-graph-id (aget claims "pat_graph_id")]
    (cond
      (nil? limit) (http/bad-request "invalid limit")
      (and cursor (nil? (index/decode-semantic-graph-cursor cursor))) (http/bad-request "invalid cursor")
      :else
      (let [^js limiter (aget env "SEMANTIC_READ_RATE_LIMITER")]
        (if-not limiter
          (http/error-response "rate limiter unavailable" 503)
          (p/let [result (.limit limiter #js {:key (str (rate-limit-subject claims) ":"
                                                       (:operation-id operation))})]
            (if (false? (aget result "success"))
              (rate-limit-response)
              (if (string? pat-graph-id)
                (p/let [graph (index/<semantic-graph-get
                               (aget env "DB") (aget claims "sub") pat-graph-id)
                        graph (when (and graph
                                         (or (nil? name)
                                             (= (string/lower-case name)
                                                (string/lower-case (:graph-name graph)))))
                                graph)]
                  (http/json-response nil {:graphs (cond-> [] graph (conj graph))}))
                (p/let [result (index/<semantic-graphs-list
                                 (aget env "DB")
                                 (aget claims "sub")
                                 {:name name :limit limit :cursor cursor})]
                  (http/json-response nil result))))))))))

(defn- handle-semantic-request [request ^js env ^js url operation]
  (p/let [claims (auth/semantic-auth-claims request env)]
    (cond
      (nil? claims) (http/unauthorized)
      (not (contains? (scopes claims) (:scope operation))) (http/error-response "insufficient scope" 403)
      (= :semantic/graphs-list (:handler operation))
      (handle-semantic-graphs-list env url claims operation)
      :else
      (let [graph-id (get-in operation [:path-params :graph-id])
            pat-graph-id (aget claims "pat_graph_id")]
        (p/let [access (cond
                         (and (string? pat-graph-id) (not= pat-graph-id graph-id))
                         (http/forbidden)

                         (string? pat-graph-id)
                         (p/let [access? (index/<user-has-access-to-graph?
                                          (aget env "DB") graph-id (aget claims "sub"))]
                           (if access?
                             (http/json-response nil {:ok true})
                             (http/forbidden)))

                         :else
                         (index-handler/graph-access-response request env graph-id))]
          (if-not (.-ok access)
            access
            (p/let [e2ee? (index/<graph-e2ee? (aget env "DB") graph-id)]
              (cond
                (nil? e2ee?) (http/not-found)
                (and (:edge? operation) (not e2ee?))
                (http/bad-request "operation requires an E2EE graph")
                :else
                (let [binding-name (if (= :read (:rate-class operation))
                                     "SEMANTIC_READ_RATE_LIMITER"
                                     "SEMANTIC_WRITE_RATE_LIMITER")
                      ^js limiter (aget env binding-name)]
                  (if-not limiter
                    (http/error-response "rate limiter unavailable" 503)
                    (p/let [result (.limit limiter #js {:key (str (rate-limit-subject claims) ":"
                                                               (:operation-id operation) ":" graph-id)})]
                      (cond
                        (false? (aget result "success")) (rate-limit-response)
                        (:edge? operation)
                        (e2ee-handler/handle {:request request :env env
                                              :handler (:handler operation)
                                              :graph-id graph-id})
                        :else
                        (forward-semantic-request request env operation url e2ee? claims)))))))))))))

(defn- request-user-id
  [request]
  (let [token (auth/token-from-request request)
        claims (when (string? token)
                 (auth/unsafe-jwt-claims token))
        user-id (some-> claims (aget "sub"))]
    (when (string? user-id)
      user-id)))

(defn- <safe-touch-activity!
  [request ^js env graph-id]
  (let [db (aget env "DB")
        user-id (request-user-id request)]
    (if (and db (string? graph-id))
      (try
        (-> (p/let [_ (index/<graph-activity-touch! db graph-id)
                    _ (when (string? user-id)
                        (index/<user-activity-touch! db user-id))]
              nil)
            (p/catch (fn [error]
                       (log/warn :db-sync/activity-touch-failed
                                 {:graph-id graph-id
                                  :user-id user-id
                                  :error error})
                       nil)))
        (catch :default error
          (log/warn :db-sync/activity-touch-failed
                    {:graph-id graph-id
                     :user-id user-id
                     :error error})
          (p/resolved nil)))
      (p/resolved nil))))

(defn handle-worker-fetch [request ^js env]
  (->
   (p/do
     (let [url (platform/request-url request)
           path (.-pathname url)
           method (.-method request)]
       (cond
         (= path "/health")
         (http/json-response :worker/health {:ok true})

         (= path "/openapi.json")
         (http/json-response nil (semantic-routes/openapi-document (or (aget env "COGNITO_ISSUER") "")))

         (= path discussion-push/device-path)
         (discussion-push/<register request env)

         (pat-handler/route? path)
         (pat-handler/handle request env)

         (semantic-routes/match-public method path)
         (handle-semantic-request request env url (semantic-routes/match-public method path))

         (or (= path "/graphs")
             (string/starts-with? path "/graphs/"))
         (index-handler/handle-fetch #js {:env env :d1 (aget env "DB")} request)

         (string/starts-with? path "/admin/graphs/")
         (index-handler/handle-fetch #js {:env env :d1 (aget env "DB")} request)

         (string/starts-with? path "/e2ee")
         (index-handler/handle-fetch #js {:env env :d1 (aget env "DB")} request)

         (string/starts-with? path "/assets/")
         (if (= method "OPTIONS")
           (assets-handler/handle request env)
           (if-let [{:keys [graph-id]} (assets-handler/parse-asset-path path)]
             (if (admin-token-valid? request env)
               (assets-handler/handle request env)
               (p/let [signed? (if (= method "GET") (asset-link/<valid-request? request env) false)]
                 (if signed?
                   (assets-handler/handle request env)
                   (p/let [access-resp (<non-semantic-access-response request env graph-id)]
                     (if (.-ok access-resp)
                       (assets-handler/handle request env)
                       access-resp)))))
             (http/bad-request "invalid asset path")))

         (= method "OPTIONS")
         (common/options-response)

         (string/starts-with? path "/sync/")
         (let [prefix (count "/sync/")
               rest-path (subs path prefix)
               rest-path (if (string/starts-with? rest-path "/")
                           (subs rest-path 1)
                           rest-path)
               slash-idx (or (string/index-of rest-path "/") -1)
               graph-id (if (neg? slash-idx) rest-path (subs rest-path 0 slash-idx))
               tail (if (neg? slash-idx)
                      "/"
                      (subs rest-path slash-idx))
               new-url (js/URL. (str (.-origin url) tail (.-search url)))]
           (cond
             (not (seq graph-id))
             (http/bad-request "missing graph id")

             :else
             (if (= method "OPTIONS")
               (common/options-response)
               (cond
                 (internal-sync-tail? tail)
                 (http/not-found)

                 ;; Graph storage reset is a DO-internal operation (graph
                 ;; deletion); through the public path it exists only for the
                 ;; admin token.
                 (and (= tail "/admin/reset") (not (admin-token-valid? request env)))
                 (http/not-found)

                 :else
                 (if (admin-token-valid? request env)
                   (forward-sync-request request env graph-id new-url)
                   (p/let [access-resp (<non-semantic-access-response request env graph-id)]
                     (if (.-ok access-resp)
                       (p/let [response (forward-sync-request request env graph-id new-url)
                               _ (when (< (.-status response) 400)
                                   (<safe-touch-activity! request env graph-id))]
                         response)
                       access-resp)))))))

         :else
         (http/not-found))))
   (p/catch (fn [error]
              (log/error :db-sync/dispatch-error error)
              (common/json-response
               {:error "dispatch error"}
               500)))))
