(ns logseq.db-sync.node-server-test
  (:require [cljs.test :refer [async deftest is]]
            [logseq.common.authorization :as authorization]
            [logseq.db-sync.index :as index]
            [logseq.db-sync.node.server :as node-server]
            [logseq.db-sync.platform.node :as platform-node]
            [logseq.db-sync.worker.auth :as auth]
            [logseq.db-sync.worker.handler.sync :as sync-handler]
            ["ws" :as ws]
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

(defn- <with-allowlist-server
  "Start the node server with DB_SYNC_ALLOWED_USER_IDS set to allowed (nil =
  unset), run (f {:base-url .. :port ..}), always stop the server and restore
  the env."
  [allowed f]
  (let [penv (.-env js/process)
        before (aget penv "DB_SYNC_ALLOWED_USER_IDS")
        restore! (fn []
                   (if (some? before)
                     (aset penv "DB_SYNC_ALLOWED_USER_IDS" before)
                     (js-delete penv "DB_SYNC_ALLOWED_USER_IDS")))]
    (if allowed
      (aset penv "DB_SYNC_ALLOWED_USER_IDS" allowed)
      (js-delete penv "DB_SYNC_ALLOWED_USER_IDS"))
    (-> (p/with-redefs [authorization/verify-jwt
                        (fn [token _env] (p/resolved #js {"sub" token}))]
          (p/let [{:keys [stop!] :as server}
                  (node-server/start! {:port 0
                                       :data-dir (str "tmp/db-sync-node-server-allowlist-test/" (random-uuid))})]
            (-> (f server)
                (p/finally (fn [] (stop!))))))
        (p/finally restore!))))

(defn- <get-graphs-status [base-url sub]
  (p/let [response (js/fetch (str base-url "/graphs")
                             #js {:headers #js {"authorization" (str "Bearer " sub)}})]
    (.-status response)))

(defn- <ws-outcome
  "Resolves :open when the websocket upgrade is accepted, :refused when the
  server closes or errors the connection without upgrading."
  [port sub]
  (js/Promise.
   (fn [resolve _reject]
     (let [WS (or (.-WebSocket ws) ws)
           client (new WS (str "ws://localhost:" port "/sync/graph-x?token=" sub))
           timer (js/setTimeout (fn [] (.terminate client) (resolve :timeout)) 3000)
           finish! (fn [outcome]
                     (js/clearTimeout timer)
                     (resolve outcome))]
       (.on client "open" (fn [] (.close client) (finish! :open)))
       (.on client "error" (fn [_] (finish! :refused)))
       (.on client "unexpected-response" (fn [_ _] (finish! :refused)))))))

(deftest node-server-env-passes-the-allowed-user-ids-test
  (let [penv (.-env js/process)
        before (aget penv "DB_SYNC_ALLOWED_USER_IDS")]
    (try
      (js-delete penv "DB_SYNC_ALLOWED_USER_IDS")
      (is (nil? (aget (#'node-server/make-env {} nil nil) "DB_SYNC_ALLOWED_USER_IDS")))
      (aset penv "DB_SYNC_ALLOWED_USER_IDS" "user-a,user-b")
      (is (= "user-a,user-b"
             (aget (#'node-server/make-env {} nil nil) "DB_SYNC_ALLOWED_USER_IDS")))
      (finally
        (if (some? before)
          (aset penv "DB_SYNC_ALLOWED_USER_IDS" before)
          (js-delete penv "DB_SYNC_ALLOWED_USER_IDS"))))))

(deftest node-server-without-allowlist-accepts-any-verified-user-test
  (async done
         (-> (<with-allowlist-server
              nil
              (fn [{:keys [base-url]}]
                (p/let [a (<get-graphs-status base-url "user-a")
                        x (<get-graphs-status base-url "user-x")]
                  (is (= 200 a))
                  (is (= 200 x)))))
             (p/then (fn [] (done)))
             (p/catch (fn [error]
                        (is false (str error))
                        (done))))))

(deftest node-server-owner-allowlist-http-test
  (async done
         (-> (<with-allowlist-server
              "user-a"
              (fn [{:keys [base-url]}]
                (p/let [allowed (<get-graphs-status base-url "user-a")
                        other (<get-graphs-status base-url "user-x")]
                  (is (= 200 allowed))
                  (is (= 401 other)))))
             (p/then (fn [] (done)))
             (p/catch (fn [error]
                        (is false (str error))
                        (done))))))

(deftest node-server-owner-allowlist-refuses-ws-upgrade-test
  (async done
         (let [access-checks (atom [])]
           ;; Graph access and readiness always succeed, so a refusal can
           ;; only come from the allowlist.
           (-> (p/with-redefs [index/<user-has-access-to-graph?
                               (fn [_db _graph-id user-id]
                                 (swap! access-checks conj user-id)
                                 (p/resolved true))
                               sync-handler/<ready-for-sync?
                               (fn [_ctx _graph-id] (p/resolved true))]
                 (<with-allowlist-server
                  "user-a"
                  (fn [{:keys [port]}]
                    (p/let [other (<ws-outcome port "user-x")
                            _ (is (= :refused other))
                            ;; auth rejected the user before any graph access check
                            _ (is (empty? @access-checks))
                            owner (<ws-outcome port "user-a")]
                      ;; the allowlisted owner is upgraded
                      (is (= :open owner))
                      (is (= ["user-a"] @access-checks))))))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))
