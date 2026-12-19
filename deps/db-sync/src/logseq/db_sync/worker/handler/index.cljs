(ns logseq.db-sync.worker.handler.index
  (:require [clojure.string :as string]
            [lambdaisland.glogi :as log]
            [logseq.db :as ldb]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.index :as index]
            [logseq.db-sync.worker.auth :as auth]
            [logseq.db-sync.worker.http :as http]
            [logseq.db-sync.worker.routes.index :as routes]
            [promesa.core :as p]))

(defn- index-db [^js self]
  (let [db (.-d1 self)]
    (when-not db
      (log/error :db-sync/index-db-missing {:binding "DB"}))
    db))

(defn- admin-token-valid?
  [request ^js env]
  (let [expected (aget env "DB_SYNC_ADMIN_TOKEN")
        actual (.get (.-headers request) "x-db-sync-admin-token")]
    (and (string? expected)
         (seq expected)
         (= expected actual))))

(defn- <delete-graph-do! [^js env ^js url graph-id]
  (let [^js namespace (.-LOGSEQ_SYNC_DO env)
        _ (when-not namespace
            (throw (ex-info "missing LOGSEQ_SYNC_DO binding"
                            {:graph-id graph-id
                             :binding "LOGSEQ_SYNC_DO"})))
        do-id (.idFromName namespace graph-id)
        stub (.get namespace do-id)
        reset-url (str (.-origin url) "/admin/reset")]
    (p/let [resp (.fetch stub (js/Request. reset-url #js {:method "DELETE"}))]
      (when-not (.-ok resp)
        (throw (ex-info "graph DO delete failed"
                        {:graph-id graph-id
                         :status (.-status resp)})))
      resp)))

(defn- <delete-graph-storage!
  [^js env ^js url graph-id]
  (let [delete-graph-fn (aget env "DB_SYNC_DELETE_GRAPH")]
    (if (fn? delete-graph-fn)
      (delete-graph-fn graph-id)
      (<delete-graph-do! env url graph-id))))

(defn- <close-member-sockets!
  "Closes the removed member's still-open WebSockets on the graph's Durable
  Object, so removal takes effect immediately instead of at reconnect."
  [^js env ^js url graph-id member-id]
  (let [^js namespace (.-LOGSEQ_SYNC_DO env)]
    (when (and namespace (string? member-id))
      (let [do-id (.idFromName namespace graph-id)
            stub (.get namespace do-id)
            ;; graph-id too: the node server's Durable Object stand-in finds
            ;; the graph by it
            close-url (str (.-origin url) "/internal/close-sockets?user-id=" (js/encodeURIComponent member-id)
                           "&graph-id=" (js/encodeURIComponent graph-id))
            headers #js {}
            admin-token (aget env "DB_SYNC_ADMIN_TOKEN")]
        (when (seq admin-token)
          (aset headers "x-db-sync-admin-token" admin-token))
        (-> (.fetch stub (js/Request. close-url #js {:method "POST" :headers headers}))
            (p/catch (fn [error]
                       (log/warn :db-sync/close-member-sockets-failed
                                 {:graph-id graph-id
                                  :member-id member-id
                                  :error error})
                       nil)))))))

(defn- <delete-graph! [db ^js env ^js url graph-id]
  (p/do!
   (index/<graph-delete-metadata! db graph-id)
   (<delete-graph-storage! env url graph-id)
   ;; D1 enqueues R2 cleanup atomically with removal of the graph row.
   (index/<graph-delete-index-entry! db graph-id)))

(defn- transit->base64
  "base64 of a transit-encoded raw Uint8Array, e.g. the wrapped AES key."
  [value]
  (when (string? value)
    (let [decoded (try (ldb/read-transit-str value)
                       (catch :default _ nil))]
      (when (instance? js/Uint8Array decoded)
        (js/btoa (.join (js/Array.from decoded (fn [b] (js/String.fromCharCode b))) ""))))))

(defn- <safe-user-activity-touch!
  [db user-id]
  (if (string? user-id)
    (try
      (-> (index/<user-activity-touch! db user-id)
          (p/catch (fn [error]
                     (log/warn :db-sync/activity-touch-user-failed
                               {:user-id user-id
                                :error error})
                     nil)))
      (catch :default error
        (log/warn :db-sync/activity-touch-user-failed
                  {:user-id user-id
                   :error error})
        (p/resolved nil)))
    (p/resolved nil)))

(defn- <safe-graph-activity-touch!
  [db graph-id]
  (if (string? graph-id)
    (try
      (-> (index/<graph-activity-touch! db graph-id)
          (p/catch (fn [error]
                     (log/warn :db-sync/activity-touch-graph-failed
                               {:graph-id graph-id
                                :error error})
                     nil)))
      (catch :default error
        (log/warn :db-sync/activity-touch-graph-failed
                  {:graph-id graph-id
                   :error error})
        (p/resolved nil)))
    (p/resolved nil)))

(defn ^:large-vars/cleanup-todo handle [{:keys [db ^js env request url claims route]}]
  (let [path-params (:path-params route)
        graph-id (:graph-id path-params)
        member-id (:member-id path-params)
        user-id (some-> claims (aget "sub"))]
    (case (:handler route)
      :graphs/list
      (if (string? user-id)
        (p/let [graphs (index/<index-list db user-id)
                user-rsa-key-pair (index/<user-rsa-key-pair db user-id)
                user-rsa-keys-exists?
                (and (string? (:public-key user-rsa-key-pair))
                     (string? (:encrypted-private-key user-rsa-key-pair)))]
          (http/json-response :graphs/list
                              {:graphs graphs
                               :user-rsa-keys-exists? user-rsa-keys-exists?}))
        (http/unauthorized))

      :graphs/create
      (.then (common/read-json request)
             (fn [result]
               (if (nil? result)
                 (http/bad-request "missing body")
                 (let [body (js->clj result :keywordize-keys true)
                       body (http/coerce-http-request :graphs/create body)
                       graph-id (str (random-uuid))]
                   (cond
                     (not (string? user-id))
                     (http/unauthorized)

                     (nil? body)
                     (http/bad-request "invalid body")

                     :else
                     (p/let [{:keys [graph-name schema-version graph-e2ee? graph-ready-for-use?]} body
                             graph-e2ee? (if (nil? graph-e2ee?) true (true? graph-e2ee?))
                             graph-ready-for-use? (if (nil? graph-ready-for-use?) true (true? graph-ready-for-use?))
                             name-exists? (index/<graph-name-exists? db graph-name user-id)
                             user-rsa-key-pair (index/<user-rsa-key-pair db user-id)
                             has-user-rsa-key-pair?
                             (and (string? (:public-key user-rsa-key-pair))
                                  (string? (:encrypted-private-key user-rsa-key-pair)))]
                       (if name-exists?
                         (http/bad-request "duplicate graph name")
                         (if (and graph-e2ee? (not has-user-rsa-key-pair?))
                           (http/bad-request "missing user rsa key pair")
                           (p/let [_ (index/<index-upsert! db graph-id graph-name user-id schema-version graph-e2ee? graph-ready-for-use?)
                                   _ (index/<graph-member-upsert! db graph-id user-id "manager" user-id)]
                             (http/json-response :graphs/create {:graph-id graph-id
                                                                 :graph-e2ee? graph-e2ee?
                                                                 :graph-ready-for-use? graph-ready-for-use?}))))))))))

      :graphs/access
      (cond
        (not (string? user-id))
        (http/unauthorized)

        :else
        (p/let [owns? (index/<user-has-access-to-graph? db graph-id user-id)]
          (if owns?
            (http/json-response :graphs/access {:ok true})
            (http/forbidden))))

      :graph-members/list
      (cond
        (not (string? user-id))
        (http/unauthorized)

        :else
        (p/let [can-access? (index/<user-has-access-to-graph? db graph-id user-id)]
          (if (not can-access?)
            (http/forbidden)
            (p/let [members (index/<graph-members-list db graph-id)]
              (http/json-response :graph-members/list {:members members})))))

      :graph-members/create
      (cond
        (not (string? user-id))
        (http/unauthorized)

        :else
        (.then (common/read-json request)
               (fn [result]
                 (if (nil? result)
                   (http/bad-request "missing body")
                   (let [body (js->clj result :keywordize-keys true)
                         body (http/coerce-http-request :graph-members/create body)
                         member-id (:user-id body)
                         email (:email body)
                         role (or (:role body) "member")]
                     (cond
                       (nil? body)
                       (http/bad-request "invalid body")

                       (and (not (string? member-id))
                            (not (string? email)))
                       (http/bad-request "invalid user")

                       :else
                       (p/let [manager? (index/<user-is-manager? db graph-id user-id)
                               resolved-id (if (string? member-id)
                                             (p/resolved member-id)
                                             (index/<user-id-by-email db email))]
                         (if (not manager?)
                           (http/forbidden)
                           (if-not (string? resolved-id)
                             (http/bad-request "user not found")
                             (p/let [_ (index/<graph-member-upsert! db graph-id resolved-id role user-id)]
                               (http/json-response :graph-members/create {:ok true})))))))))))

      :graph-members/update
      (cond
        (not (string? user-id))
        (http/unauthorized)

        (not (string? member-id))
        (http/bad-request "invalid user id")

        :else
        (.then (common/read-json request)
               (fn [result]
                 (if (nil? result)
                   (http/bad-request "missing body")
                   (let [body (js->clj result :keywordize-keys true)
                         body (http/coerce-http-request :graph-members/update body)
                         role (:role body)]
                     (cond
                       (nil? body)
                       (http/bad-request "invalid body")

                       :else
                       (p/let [manager? (index/<user-is-manager? db graph-id user-id)]
                         (if (not manager?)
                           (http/forbidden)
                           (p/let [_ (index/<graph-member-update-role! db graph-id member-id role)]
                             (http/json-response :graph-members/update {:ok true}))))))))))

      :graph-members/delete
      (cond
        (not (string? user-id))
        (http/unauthorized)

        (not (string? member-id))
        (http/bad-request "invalid user id")

        :else
        (p/let [manager? (index/<user-is-manager? db graph-id user-id)
                target-role (index/<graph-member-role db graph-id member-id)
                self-leave? (and (= user-id member-id)
                                 (= "member" target-role))]
          (cond
            (and manager? (not= "manager" target-role))
            (p/let [_ (index/<graph-member-delete! db graph-id member-id)
                    _ (<close-member-sockets! env url graph-id member-id)]
              (http/json-response :graph-members/delete {:ok true}))

            self-leave?
            (p/let [_ (index/<graph-member-delete! db graph-id member-id)
                    _ (<close-member-sockets! env url graph-id member-id)]
              (http/json-response :graph-members/delete {:ok true}))

            :else
            (http/forbidden))))

      :graphs/delete
      (cond
        (not (seq graph-id))
        (http/bad-request "missing graph id")

        (not (string? user-id))
        (http/unauthorized)

        :else
        ;; Deleting a graph destroys every member's server copy, so it takes a
        ;; manager (the creator is one), not mere membership.
        (p/let [manager? (index/<user-is-manager? db graph-id user-id)]
          (if (not manager?)
            (http/forbidden)
            (p/let [_ (<delete-graph! db env url graph-id)]
              (http/json-response :graphs/delete {:graph-id graph-id :deleted true})))))

      :admin-graphs/delete
      (if (seq graph-id)
        (p/let [_ (<delete-graph! db env url graph-id)]
          (http/json-response :graphs/delete {:graph-id graph-id :deleted true}))
        (http/bad-request "missing graph id"))

      :e2ee/user-keys-get
      (if (string? user-id)
        (p/let [pair (index/<user-rsa-key-pair db user-id)]
          (http/json-response :e2ee/user-keys (or pair {})))
        (http/unauthorized))

      :e2ee/user-keys-post
      (.then (common/read-json request)
             (fn [result]
               (if (nil? result)
                 (http/bad-request "missing body")
                 (let [body (js->clj result :keywordize-keys true)
                       body (http/coerce-http-request :e2ee/user-keys body)]
                   (cond
                     (not (string? user-id))
                     (http/unauthorized)

                     (nil? body)
                     (http/bad-request "invalid body")

                     :else
                     (let [{:keys [public-key encrypted-private-key]} body]
                       (p/let [_ (index/<user-rsa-key-pair-upsert! db user-id public-key encrypted-private-key)]
                         (http/json-response :e2ee/user-keys {:public-key public-key
                                                              :encrypted-private-key encrypted-private-key}))))))))

      :e2ee/user-public-key-get
      (let [email (.get (.-searchParams url) "email")]
        (p/let [public-key (index/<user-rsa-public-key-by-email db email)]
          (http/json-response :e2ee/user-public-key
                              (cond-> {}
                                (some? public-key)
                                (assoc :public-key public-key)))))

      :e2ee/graph-aes-key-get
      (cond
        (not (string? user-id))
        (http/unauthorized)

        :else
        (p/let [access? (index/<user-has-access-to-graph? db graph-id user-id)]
          (if (not access?)
            (http/forbidden)
            (p/let [encrypted-aes-key (index/<graph-encrypted-aes-key db graph-id user-id)]
              (http/json-response :e2ee/graph-aes-key
                                  {:encrypted-aes-key encrypted-aes-key
                                   :encrypted-aes-key-base64 (transit->base64 encrypted-aes-key)})))))

      :e2ee/graph-aes-key-post
      (cond
        (not (string? user-id))
        (http/unauthorized)

        :else
        (.then (common/read-json request)
               (fn [result]
                 (if (nil? result)
                   (http/bad-request "missing body")
                   (let [body (js->clj result :keywordize-keys true)
                         body (http/coerce-http-request :e2ee/graph-aes-key body)]
                     (if (nil? body)
                       (http/bad-request "invalid body")
                       (p/let [access? (index/<user-has-access-to-graph? db graph-id user-id)]
                         (if (not access?)
                           (http/forbidden)
                           (let [{:keys [encrypted-aes-key]} body]
                             (p/let [_ (index/<graph-encrypted-aes-key-upsert! db graph-id user-id encrypted-aes-key)]
                               (http/json-response :e2ee/graph-aes-key {:encrypted-aes-key encrypted-aes-key})))))))))))

      :e2ee/grant-access
      (if (not (string? user-id))
        (http/unauthorized)
        (.then (common/read-json request)
               (fn [result]
                 (if (nil? result)
                   (http/bad-request "missing body")
                   (let [body (js->clj result :keywordize-keys true)
                         body (http/coerce-http-request :e2ee/grant-access body)]
                     (if (nil? body)
                       (http/bad-request "invalid body")
                       (p/let [manager? (index/<user-is-manager? db graph-id user-id)]
                         (if (not manager?)
                           (http/forbidden)
                           (let [entries (:target-user-email+encrypted-aes-key-coll body)
                                 missing (atom [])]
                             (p/let [_ (p/all
                                        (map (fn [entry]
                                               (let [email (:email entry)
                                                     encrypted-aes-key (:encrypted-aes-key entry)]
                                                 (p/let [target-user-id (index/<user-id-by-email db email)
                                                         access? (and target-user-id
                                                                      (index/<user-has-access-to-graph? db graph-id target-user-id))]
                                                   (if (and target-user-id access?)
                                                     (index/<graph-encrypted-aes-key-upsert! db graph-id target-user-id encrypted-aes-key)
                                                     (swap! missing conj email)))))
                                             entries))]
                               (http/json-response :e2ee/grant-access
                                                   (cond-> {:ok true}
                                                     (seq @missing)
                                                     (assoc :missing-users @missing)))))))))))))

      (http/not-found))))

(defn handle-fetch [^js self request]
  (let [db (index-db self)
        env (.-env self)
        url (js/URL. (.-url request))
        path (.-pathname url)
        method (.-method request)]
    (try
      (cond
        (contains? #{"OPTIONS" "HEAD"} method)
        (common/options-response)

        (nil? db)
        (http/error-response "server error" 500)

        :else
        (let [route (routes/match-route method path)]
          (cond
            (nil? route)
            (http/not-found)

            (= :admin-graphs/delete (:handler route))
            (if (admin-token-valid? request env)
              (handle {:db db
                       :env env
                       :request request
                       :url url
                       :claims nil
                       :route route})
              (http/unauthorized))

            :else
            (p/let [claims (auth/semantic-auth-claims request env)]
              (cond
                (nil? claims)
                (http/unauthorized)

                ;; Tokens granted to third-party OAuth clients are confined to
                ;; the semantic API surface and never reach the index routes
                ;; (and their users are not upserted).
                (auth/third-party-oauth-token? claims env)
                (http/error-response "insufficient scope" 403)

                :else
                (p/let [_ (when (nil? (aget claims "pat_id"))
                            (index/<user-upsert! db claims))]
                    (if (and (string? (aget claims "pat_graph_id"))
                             ;; PAT claims may only fetch their graph's wrapped AES key (agent bootstrap)
                             (not (and (= :e2ee/graph-aes-key-get (:handler route))
                                       (= (aget claims "pat_graph_id")
                                          (some-> route :path-params :graph-id))
                                       (contains? (into #{} (string/split (or (aget claims "scope") "") #"\s+"))
                                                  "logseq/read"))))
                      (http/forbidden)
                      (p/let [user-id (aget claims "sub")
                              _ (<safe-user-activity-touch! db user-id)
                              response (handle {:db db
                                                :env env
                                                :request request
                                                :url url
                                                :claims claims
                                                :route route})
                              graph-id (some-> route :path-params :graph-id)
                              _ (when (and (string? user-id)
                                           (string? graph-id)
                                           (< (.-status response) 400))
                                  (<safe-graph-activity-touch! db graph-id))]
                        response))))))))
      (catch :default error
        (js/console.error "DEBUG handle-fetch error:" error)
        (log/error :db-sync/index-error error)
        (http/error-response "server error" 500)))))

(def ^:private graph-access-cache-ttl-ms 5000)
(def ^:private graph-access-cache-capacity 256)
(defonce ^:private *graph-access-cache (atom {}))

(defn- now-ms []
  (.now js/Date))

(defn- unauthorized-timing [jwt-verify-ms]
  {:access-ok? false
   :cache-hit? false
   :jwt-verify-ms jwt-verify-ms
   :access-query-ms 0
   :access-check-ms jwt-verify-ms})

(defn- fresh-cache?
  [cached-at current-ms]
  (and (number? cached-at)
       (< (- current-ms cached-at) graph-access-cache-ttl-ms)))

(defn- lookup-graph-access-cache
  [graph-id token current-ms]
  (let [cache-key [graph-id token]]
    (when-let [{:keys [allowed? cached-at]} (get @*graph-access-cache cache-key)]
      (if (fresh-cache? cached-at current-ms)
        {:allowed? allowed?}
        (do
          (swap! *graph-access-cache dissoc cache-key)
          nil)))))

(defn- prune-graph-access-cache
  [cache current-ms]
  (let [fresh (into {}
                    (filter (fn [[_ {:keys [cached-at]}]]
                              (fresh-cache? cached-at current-ms)))
                    cache)]
    (if (<= (count fresh) graph-access-cache-capacity)
      fresh
      (let [drop-count (- (count fresh) graph-access-cache-capacity)]
        (->> fresh
             (sort-by (comp :cached-at val))
             (drop drop-count)
             (into {}))))))

(defn- cache-graph-access!
  [graph-id token allowed? current-ms]
  (let [cache-key [graph-id token]]
    (swap! *graph-access-cache
           (fn [cache]
             (-> cache
                 (assoc cache-key {:allowed? allowed? :cached-at current-ms})
                 (prune-graph-access-cache current-ms))))))

(defn graph-access-response-with-timing
  [request env graph-id]
  (let [token (auth/token-from-request request)
        db (aget env "DB")]
    (cond
      (or (not (string? token))
          (not (seq token)))
      (p/resolved {:response (http/unauthorized)
                   :timing (unauthorized-timing 0)})

      (nil? db)
      (p/resolved {:response (http/error-response "server error" 500)
                   :timing {:access-ok? false
                            :cache-hit? false}})

      :else
      (let [current-ms (now-ms)]
        (if-let [{:keys [allowed?]} (lookup-graph-access-cache graph-id token current-ms)]
          (p/resolved {:response (if allowed?
                                   (http/json-response :graphs/access {:ok true})
                                   (http/forbidden))
                       :timing {:access-ok? allowed?
                                :cache-hit? true
                                :jwt-verify-ms 0
                                :access-query-ms 0
                                :access-check-ms 0}})
          (let [jwt-start-ms (now-ms)]
            (->
             (p/let [claims (auth/auth-claims request env)
                     jwt-end-ms (now-ms)
                     jwt-verify-ms (- jwt-end-ms jwt-start-ms)]
               (if (nil? claims)
                 {:response (http/unauthorized)
                  :timing (unauthorized-timing jwt-verify-ms)}
                 (let [user-id (aget claims "sub")]
                   (if-not (string? user-id)
                     {:response (http/unauthorized)
                      :timing (unauthorized-timing jwt-verify-ms)}
                     (p/let [query-start-ms (now-ms)
                             access? (index/<user-has-access-to-graph? db graph-id user-id)
                             query-end-ms (now-ms)
                             access-query-ms (- query-end-ms query-start-ms)
                             access-check-ms (+ jwt-verify-ms access-query-ms)
                             _ (cache-graph-access! graph-id token (true? access?) query-end-ms)
                             response (if access?
                                        (http/json-response :graphs/access {:ok true})
                                        (http/forbidden))]
                       {:response response
                        :timing {:access-ok? (true? access?)
                                 :cache-hit? false
                                 :jwt-verify-ms jwt-verify-ms
                                 :access-query-ms access-query-ms
                                 :access-check-ms access-check-ms}})))))
             (p/catch (fn [error]
                        (log/error :db-sync/index-error error)
                        (p/resolved {:response (http/error-response "server error" 500)
                                     :timing {:access-ok? false
                                              :cache-hit? false}}))))))))))

(defn graph-access-response [request env graph-id]
  (p/let [{:keys [response]} (graph-access-response-with-timing request env graph-id)]
    response))
