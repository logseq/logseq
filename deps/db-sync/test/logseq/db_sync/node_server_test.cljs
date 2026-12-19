(ns logseq.db-sync.node-server-test
  (:require ["fs" :as fs]
            ["os" :as os]
            ["path" :as node-path]
            ["ws" :as ws]
            [cljs.test :refer [async deftest is]]
            [logseq.common.authorization :as authorization]
            [logseq.db-sync.checksum :as checksum]
            [logseq.db-sync.index :as index]
            [logseq.db-sync.node.server :as node-server]
            [logseq.db-sync.node.storage :as node-storage]
            [logseq.db-sync.platform.node :as platform-node]
            [logseq.db-sync.storage :as storage]
            [logseq.db-sync.worker.auth :as auth]
            [promesa.core :as p]))

(defn- fetch-with-timeout [url timeout-ms]
  (let [timeout-sentinel ::timeout]
    {:sentinel timeout-sentinel
     :promise (js/Promise.
               (fn [resolve reject]
                 (let [controller (js/AbortController.)
                       timeout-id (js/setTimeout
                                   (fn []
                                     (.abort controller))
                                   timeout-ms)]
                   (-> (js/fetch url #js {:method "GET"
                                          :headers #js {"authorization" "Bearer test.token.sig"}
                                          :signal (.-signal controller)})
                       (.then (fn [response]
                                (js/clearTimeout timeout-id)
                                (resolve response)))
                       (.catch (fn [error]
                                 (js/clearTimeout timeout-id)
                                 (if (= "AbortError" (.-name error))
                                   (resolve timeout-sentinel)
                                   (reject error))))))))}))

(defn- <json-request [url method token body]
  (js/fetch url
            (clj->js (cond-> {:method method
                              :signal (js/AbortSignal.timeout 5000)
                              :headers {"authorization" (str "Bearer " token)
                                        "content-type" "application/json"}}
                       (some? body)
                       (assoc :body (js/JSON.stringify (clj->js body)))))))

(defn- response-graph-ids [body]
  (mapv #(aget % "graph-id") (aget body "graphs")))

(defn- <exercise-stale-creation-id-lifecycle
  [base-url device-a-token device-b-token {:keys [graph-name stale-creation-id fresh-creation-id ready?]}]
  (let [create-payload {:creation-id stale-creation-id
                        :graph-name graph-name
                        :schema-version "65"
                        :graph-e2ee? false
                        :graph-ready-for-use? ready?}
        graphs-url (str base-url "/graphs")]
    (p/let [first-response (<json-request graphs-url "POST" device-a-token create-payload)
            first-body (.json first-response)
            retry-response (<json-request graphs-url "POST" device-a-token create-payload)
            retry-body (.json retry-response)
            graph-id (aget retry-body "graph-id")
            delete-response (<json-request (str graphs-url "/" graph-id) "DELETE" device-b-token nil)
            stale-response (<json-request graphs-url "POST" device-a-token create-payload)
            stale-body (.json stale-response)
            list-response (<json-request graphs-url "GET" device-a-token nil)
            list-body (.json list-response)
            listed-ids (set (response-graph-ids list-body))
            fresh-response (<json-request graphs-url "POST" device-a-token (assoc create-payload :creation-id fresh-creation-id))
            fresh-body (.json fresh-response)
            fresh-graph-id (aget fresh-body "graph-id")
            final-list-response (<json-request graphs-url "GET" device-a-token nil)
            final-list-body (.json final-list-response)
            final-listed-ids (set (response-graph-ids final-list-body))]
      (is (= 200 (.-status first-response)))
      (is (= 200 (.-status retry-response)))
      (is (string? graph-id))
      (is (= (aget first-body "graph-id") graph-id))
      (is (= ready? (aget retry-body "graph-ready-for-use?")))
      (is (= 200 (.-status delete-response)))
      (is (= 410 (.-status stale-response)))
      (is (= "graph deleted" (aget stale-body "error")))
      (is (not (contains? listed-ids graph-id)))
      (is (= 200 (.-status fresh-response)))
      (is (string? fresh-graph-id))
      (is (not= graph-id fresh-graph-id))
      (is (= 200 (.-status final-list-response)))
      (is (contains? final-listed-ids fresh-graph-id))
      (is (not (contains? final-listed-ids graph-id))))))

(deftest node-server-stale-creation-id-cannot-resurrect-deleted-graph-test
  (async done
    (let [dir (.mkdtempSync fs (node-path/join (os/tmpdir) "db-sync-creation-id-"))
          stop-server! (atom nil)]
      (-> (p/with-redefs [authorization/verify-jwt
                          (fn [token _env]
                            (p/resolved
                             (case token
                               "device-a-jwt" #js {"sub" "owner"}
                               "device-b-jwt" #js {"sub" "owner"}
                               nil)))]
            (p/let [{:keys [base-url stop!]} (node-server/start! {:port 0 :data-dir dir})
                    _ (reset! stop-server! stop!)
                    _ (<exercise-stale-creation-id-lifecycle
                       base-url "device-a-jwt" "device-b-jwt"
                       {:graph-name "Ready lifecycle graph"
                        :stale-creation-id "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                        :fresh-creation-id "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
                        :ready? true})
                    _ (<exercise-stale-creation-id-lifecycle
                       base-url "device-a-jwt" "device-b-jwt"
                       {:graph-name "Pending lifecycle graph"
                        :stale-creation-id "cccccccccccccccccccccccccccccccc"
                        :fresh-creation-id "dddddddddddddddddddddddddddddddd"
                        :ready? false})]
              nil))
          (p/catch #(is false (str %)))
          (p/then (fn [_]
                    (p/let [_ (when-let [stop! @stop-server!] (stop!))]
                      (.rmSync fs dir #js {:recursive true :force true}))))
          (p/catch #(is false (str %)))
          (p/finally done)))))

(deftest request-from-node-origin-test
  (doseq [[headers opts expected]
          [[#js {"host" "sync.example.test"
                 "x-forwarded-proto" "HTTPS, http"}
            {}
            "https://sync.example.test/sync/graph-1/snapshot/download"]
           [#js {"host" "127.0.0.1:8787"
                 "x-forwarded-proto" "http"}
            {:scheme "https" :host "sync.example.test:9443"}
            "https://sync.example.test:9443/sync/graph-1/snapshot/download"]]]
    (let [request (platform-node/request-from-node
                  #js {:method "GET"
                       :url "/sync/graph-1/snapshot/download"
                       :headers headers}
                  opts)]
      (is (= expected (.-url request))))))

(deftest node-server-env-passes-the-admin-token-test
  (let [penv (.-env js/process)
        before (aget penv "DB_SYNC_ADMIN_TOKEN")]
    (try
      (aset penv "DB_SYNC_ADMIN_TOKEN" "test-admin-token")
      (is (= "test-admin-token"
             (aget (#'node-server/make-env {} nil nil) "DB_SYNC_ADMIN_TOKEN")))
      (finally
        (if (some? before)
          (aset penv "DB_SYNC_ADMIN_TOKEN" before)
          (js-delete penv "DB_SYNC_ADMIN_TOKEN"))))))

(deftest node-server-personal-access-tokens-allow-graph-owners-without-rtc-groups-test
  (async done
         (let [dir (.mkdtempSync fs (node-path/join (os/tmpdir) "db-sync-pat-"))
               stop-server! (atom nil)
               graph-id (str (random-uuid))
               shared-graph-id (str (random-uuid))
               <request (fn [url method token body]
                          (js/fetch url
                                    (clj->js (cond-> {:method method
                                                     :signal (js/AbortSignal.timeout 5000)
                                                     :headers {"authorization" (str "Bearer " token)
                                                               "content-type" "application/json"}}
                                               body (assoc :body (js/JSON.stringify (clj->js body)))))))]
           (-> (p/with-redefs [authorization/verify-jwt
                               (fn [token _env]
                                 (p/resolved
                                  (case token
                                    "owner-jwt" #js {"sub" "owner"
                                                     "aud" "desktop-client"
                                                     "token_use" "id"
                                                     "cognito:groups" #js ["unrelated"]}
                                    "manager-jwt" #js {"sub" "manager"
                                                       "aud" "desktop-client"
                                                       "token_use" "id"
                                                       "cognito:groups" #js ["unrelated"]}
                                    "rtc-manager-jwt" #js {"sub" "manager"
                                                           "aud" "desktop-client"
                                                           "token_use" "id"
                                                           "cognito:groups" #js ["team"]}
                                    "owner-access-token" #js {"sub" "owner"
                                                              "client_id" "desktop-client"
                                                              "token_use" "access"
                                                              "scope" "logseq/read"}
                                    nil)))]
                 (p/let [{:keys [base-url env stop!]} (node-server/start! {:port 0 :data-dir dir
                                                                        :cognito-client-id "desktop-client"})
                         _ (reset! stop-server! stop!)
                         db (aget env "DB")
                         _ (index/<create-graph! db graph-id "Test graph" "owner" nil false true)
                         _ (index/<graph-member-upsert! db graph-id "manager" "manager" "owner")
                         _ (index/<create-graph! db shared-graph-id "Shared graph" "another-owner" nil false true)
                         _ (index/<graph-member-upsert! db shared-graph-id "owner" "manager" "another-owner")
                         path (str base-url "/api/v1/personal-access-tokens")
                         body {:graph-id graph-id :permission "read"}
                         created (<request path "POST" "owner-jwt" body)
                         created-body (.json created)
                         token-id (aget created-body "id")
                         manager-create (<request path "POST" "manager-jwt" body)
                         rtc-manager-create (<request path "POST" "rtc-manager-jwt" body)
                         unauthorized (<request path "POST" "invalid-jwt" body)
                         oauth-create (<request path "POST" "owner-access-token" (assoc body :permission "write"))
                         oauth-list (<request path "GET" "owner-access-token" nil)
                         revoke-url (str path "/" token-id)
                         oauth-revoke (<request revoke-url "DELETE" "owner-access-token" nil)
                         listed (<request path "GET" "owner-jwt" nil)
                         listed-body (.json listed)
                         manager-list (<request path "GET" "manager-jwt" nil)
                         manager-body (.json manager-list)
                         rtc-manager-list (<request path "GET" "rtc-manager-jwt" nil)
                         rtc-manager-body (.json rtc-manager-list)
                         revoked (<request revoke-url "DELETE" "owner-jwt" nil)
                         after-revoke (<request path "GET" "owner-jwt" nil)
                         after-revoke-body (.json after-revoke)
                         _ (index/<graph-ready-for-use-set! db graph-id false)
                         pending-graph-create (<request path "POST" "owner-jwt" body)]
                   (is (= 201 (.-status created)))
                   (is (= 403 (.-status manager-create)))
                   (is (= 201 (.-status rtc-manager-create)))
                   (is (= 401 (.-status unauthorized)))
                   (is (= 401 (.-status oauth-create)))
                   (is (= 401 (.-status oauth-list)))
                   (is (= 401 (.-status oauth-revoke)))
                   (is (= 200 (.-status listed)))
                   (is (string? token-id))
                   (is (= [token-id] (mapv #(aget % "id") (aget listed-body "tokens"))))
                   (is (= [graph-id] (mapv #(aget % "graph-id") (aget listed-body "creatable-graphs"))))
                   (is (= [] (js->clj (aget manager-body "creatable-graphs"))))
                   (is (nil? (aget rtc-manager-body "creatable-graphs")))
                   (is (= 204 (.-status revoked)))
                   (is (empty? (aget after-revoke-body "tokens")))
                   (is (= 403 (.-status pending-graph-create)))))
               (p/catch #(is false (str %)))
               (p/then (fn [_]
                         (p/let [_ (when-let [stop! @stop-server!] (stop!))]
                           (.rmSync fs dir #js {:recursive true :force true}))))
               (p/catch #(is false (str %)))
               (p/finally done)))))

(deftest node-server-returns-500-when-auth-claims-rejects-test
  (async done
         (let [stop-server! (atom nil)
               test-url (atom nil)]
           (-> (p/with-redefs [auth/auth-claims
                               (fn [_request _env]
                                 (p/rejected (ex-info "jwks" {})))]
                 (p/let [{:keys [base-url stop!]} (node-server/start! {:port 0
                                                                       :data-dir (str "tmp/db-sync-node-server-test/" (random-uuid))})
                         _ (reset! stop-server! stop!)
                         _ (reset! test-url (str base-url "/graphs"))
                         {:keys [promise sentinel]} (fetch-with-timeout @test-url 1200)
                         response promise]
                   (if (identical? response sentinel)
                     (is false "request timed out")
                     (p/let [body (.json response)]
                       (is (= 500 (.-status response)))
                       (is (= "server error" (aget body "error")))))))
               (p/then
                (fn []
                  (if-let [stop! @stop-server!]
                    (-> (stop!)
                        (p/then (fn [] (done)))
                        (p/catch (fn [error]
                                   (is false (str error))
                                   (done))))
                    (done))))
               (p/catch
                (fn [error]
                  (if-let [stop! @stop-server!]
                    (-> (stop!)
                        (p/then (fn []
                                  (is false (str error))
                                  (done)))
                        (p/catch (fn [stop-error]
                                   (is false (str error))
                                   (is false (str stop-error))
                                   (done))))
                    (do
                      (is false (str error))
                      (done)))))))))

(deftest node-server-request-origin-uses-configured-base-url-host-test
  (async done
         (let [stop-server! (atom nil)
               request-opts (atom [])
               original-request-from-node platform-node/request-from-node]
           (-> (p/with-redefs [platform-node/request-from-node
                               (fn [req opts]
                                 (swap! request-opts conj opts)
                                 (original-request-from-node req opts))]
                 (p/let [{:keys [port stop!]} (node-server/start! {:port 0
                                                                   :base-url "https://sync.example.test:9443"
                                                                   :data-dir (str "tmp/db-sync-node-server-base-url-test/" (random-uuid))})
                         _ (reset! stop-server! stop!)
                         response (js/fetch (str "http://localhost:" port "/health"))]
                   (is (= 200 (.-status response)))
                   (is (some #(= {:scheme "https"
                                  :host "sync.example.test:9443"}
                                %)
                             @request-opts))))
               (p/then
                (fn []
                  (if-let [stop! @stop-server!]
                    (-> (stop!)
                        (p/then (fn [] (done)))
                        (p/catch (fn [error]
                                   (is false (str error))
                                   (done))))
                    (done))))
               (p/catch
                (fn [error]
                  (if-let [stop! @stop-server!]
                    (-> (stop!)
                        (p/then (fn []
                                  (is false (str error))
                                  (done)))
                        (p/catch (fn [stop-error]
                                   (is false (str error))
                                   (is false (str stop-error))
                                   (done))))
                    (do
                      (is false (str error))
                      (done)))))))))

(deftest node-server-logs-request-failed-marker-when-auth-claims-rejects-test
  (async done
         (let [stop-server! (atom nil)
               original-console-error (.-error js/console)
               logged-errors (atom [])]
           (aset js/console
                 "error"
                 (fn [& args]
                   (swap! logged-errors conj args)))
           (-> (p/with-redefs [auth/auth-claims
                               (fn [_request _env]
                                 (p/rejected (ex-info "jwks" {})))]
                 (p/let [{:keys [base-url stop!]} (node-server/start! {:port 0
                                                                       :data-dir (str "tmp/db-sync-node-server-log-test/" (random-uuid))})
                         _ (reset! stop-server! stop!)
                         _ (reset! logged-errors [])
                         {:keys [promise sentinel]} (fetch-with-timeout (str base-url "/graphs") 1200)
                         response promise]
                   (if (identical? response sentinel)
                     (is false "request timed out")
                     (do
                       (is (= 500 (.-status response)))
                       (is (some #(= ":db-sync/node-request-failed" (first %))
                                 @logged-errors))))))
               (p/then
                (fn []
                  (aset js/console "error" original-console-error)
                  (if-let [stop! @stop-server!]
                    (-> (stop!)
                        (p/then (fn [] (done)))
                        (p/catch (fn [error]
                                   (is false (str error))
                                   (done))))
                    (done))))
               (p/catch
                (fn [error]
                  (aset js/console "error" original-console-error)
                  (if-let [stop! @stop-server!]
                    (-> (stop!)
                        (p/then (fn []
                                  (is false (str error))
                                  (done)))
                        (p/catch (fn [stop-error]
                                   (is false (str error))
                                   (is false (str stop-error))
                                   (done))))
                    (do
                      (is false (str error))
                      (done)))))))))

(deftest delete-graph-during-websocket-admission-test
  (async done
    (let [dir (.mkdtempSync fs (node-path/join (os/tmpdir) "db-sync-delete-"))
          graph-id (str (random-uuid))
          result (p/deferred)
          started (p/deferred)
          resume (p/deferred)
          recompute checksum/<recompute-checksum-in-mode]
      (-> (p/with-redefs [auth/auth-claims (fn [_ _] (p/resolved #js {:sub "owner"}))
                          checksum/<recompute-checksum-in-mode
                          (fn [db e2ee? signal]
                            (p/resolve! started signal)
                            (p/then resume (fn [_] (recompute db e2ee? signal))))]
            (p/let [{:keys [port env registry stop!]} (node-server/start! {:port 0 :data-dir dir})]
              (-> (p/let [_ (index/<create-graph! (aget env "DB") graph-id "Test" "owner" nil false true)
                          {:keys [sql]} (node-storage/open-graph-db dir graph-id)
                          _ (storage/init-schema! sql)
                          _ (storage/set-checksum! sql "0000000000000001")
                          _ (.close sql)
                          client (new ws/WebSocket (str "ws://127.0.0.1:" port "/sync/" graph-id)
                                                   #js {:handshakeTimeout 5000})
                          _ (.on ^js client "unexpected-response"
                                 (fn [_ ^js response]
                                   (.resume response)
                                   (p/resolve! result (.-statusCode response))))
                          _ (.on ^js client "open" (fn []
                                                     (.terminate ^js client)
                                                     (p/resolve! result 101)))
                          _ (.on ^js client "error" #(p/reject! result %))
                          signal (p/race [started result])
                          ctx (get @registry graph-id)]
                    ((aget env "DB_SYNC_DELETE_GRAPH") graph-id)
                    (p/resolve! resume nil)
                    (is (.-aborted ^js signal))
                    (is (nil? (.-conn ^js ctx)))
                    (is (nil? (get @registry graph-id)))
                    (p/let [status result]
                      (is (= 409 status))))
                  (p/finally stop!))))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn []
                       (.rmSync fs dir #js {:recursive true :force true})
                       (done)))))))

(deftest node-sync-settings-use-the-routed-graph-test
  (async done
    (let [dir (.mkdtempSync fs (node-path/join (os/tmpdir) "db-sync-route-"))]
      (-> (p/let [{:keys [base-url env stop!]} (node-server/start! {:port 0 :data-dir dir})]
            (aset env "DB_SYNC_ADMIN_TOKEN" "local-test")
            (-> (p/let [db (aget env "DB")
                        _ (index/<create-graph! db "active" "Active" "owner" nil false true)
                        _ (index/<create-graph! db "pending" "Pending" "owner" nil true false)
                        response (js/fetch (str base-url "/sync/active/pull?graph-id=pending")
                                           #js {:headers #js {"x-db-sync-admin-token" "local-test"
                                                              "x-graph-id" "pending"}})]
                  (is (= 200 (.-status response))))
                (p/finally stop!)))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn []
                       (.rmSync fs dir #js {:recursive true :force true})
                       (done)))))))
