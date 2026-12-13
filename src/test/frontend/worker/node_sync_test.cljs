(ns frontend.worker.node-sync-test
  (:require
   [cljs.test :refer [async deftest is]]
   [frontend.worker.platform :as platform]
   [frontend.worker.state :as worker-state]
   [frontend.worker.sync :as db-sync]
   [frontend.worker.sync.auth :as sync-auth]
   [frontend.worker.sync.client-op :as client-op]
   [frontend.worker.sync.util :as sync-util]
   [logseq.common.util :as common-util]
   [promesa.core :as p]))

(def ^:private test-repo "test-db-sync-repo")

(deftest cli-refreshes-expired-token-before-reconnecting-test
  (async done
         (let [now (atom 1000)
               state-prev @worker-state/*state
               token (fn [exp] (str "e30." (js/btoa (js/JSON.stringify #js {:exp exp})) ".sig"))
               initial (token 2)
               fresh (token 3)
               refresh-calls (atom 0)]
           (swap! worker-state/*state assoc :auth/id-token initial)
           (-> (p/with-redefs [platform/current (fn [] {:env {:runtime :node :owner-source :cli}})
                               common-util/time-ms (fn [] @now)
                               sync-auth/<refresh-id&access-token
                               (fn []
                                 (swap! refresh-calls inc)
                                 (p/resolved {:id-token fresh :access-token "new-access"}))]
                 (p/let [before (db-sync/<resolve-ws-token)
                         _ (reset! now 2000)
                         after (db-sync/<resolve-ws-token)
                         reused (db-sync/<resolve-ws-token)]
                   (is (= initial before))
                   (is (= fresh after reused (worker-state/get-id-token)))
                   (is (= "new-access" (:auth/access-token @worker-state/*state)))
                   (is (= 1 @refresh-calls))))
               (p/catch (fn [error] (is false (str error))))
               (p/finally (fn []
                            (reset! worker-state/*state state-prev)
                            (done)))))))

(deftest stop-during-initial-refresh-cancels-start-test
  (async done
         (let [started (p/deferred)
               refresh (p/deferred)
               connections (atom 0)]
           (-> (p/with-redefs [worker-state/*state (atom {:auth/refresh-token "session"})
                               worker-state/*db-sync-client (atom nil)
                               worker-state/*db-sync-config (atom {:ws-url "wss://example.test/sync/%s"})
                               platform/current (fn [] {:env {:runtime :node :owner-source :cli}})
                               sync-util/get-graph-id (constantly "graph-1")
                               worker-state/get-client-ops-conn (constantly true)
                               client-op/get-local-tx (constantly 0)
                               client-op/update-graph-uuid (constantly nil)
                               sync-auth/<refresh-id&access-token (fn []
                                                                    (p/resolve! started true)
                                                                    refresh)
                               db-sync/connect! (fn [& _] (swap! connections inc))]
                 (let [start (db-sync/start! test-repo)]
                   (p/let [_ started
                           _ (db-sync/stop!)
                           _ (p/resolve! refresh {:id-token "late-token"})
                           _ start]
                     (is (nil? @worker-state/*db-sync-client))
                     (is (nil? (worker-state/get-id-token)))
                     (is (zero? @connections)))))
               (p/catch (fn [error] (is false (str error))))
               (p/finally (fn [] (done)))))))

(deftest stop-during-token-refresh-cancels-reconnect-test
  (async done
         (let [client (#'db-sync/ensure-client-state! test-repo)
               started (p/deferred)
               refresh (p/deferred)
               connections (atom 0)]
           (-> (p/with-redefs [worker-state/*state (atom {:auth/refresh-token "session"})
                               worker-state/*db-sync-client (atom client)
                               sync-auth/<refresh-id&access-token (fn []
                                                                    (p/resolve! started true)
                                                                    refresh)
                               db-sync/connect! (fn [& _] (swap! connections inc))]
                 (let [reconnect (#'db-sync/<reconnect! test-repo client "wss://example.test/sync/1")]
                   (p/let [_ started
                           _ (db-sync/stop!)
                           _ (p/resolve! refresh {:id-token "late-token"})
                           _ reconnect]
                     (is (nil? @worker-state/*db-sync-client))
                     (is (nil? (worker-state/get-id-token)))
                     (is (zero? @connections)))))
               (p/catch (fn [error] (is false (str error))))
               (p/finally (fn [] (done)))))))

(deftest refresh-cannot-overwrite-replacement-login-test
  (async done
         (let [started (p/deferred)
               refresh (p/deferred)
               replacement {:auth/refresh-token "session-b"
                            :auth/id-token "id-b"
                            :auth/access-token "access-b"}]
           (-> (p/with-redefs [worker-state/*state (atom {:auth/refresh-token "session-a"})
                               sync-auth/<refresh-id&access-token (fn []
                                                                    (p/resolve! started true)
                                                                    refresh)]
                 (let [token (db-sync/<resolve-ws-token)]
                   (p/let [_ started
                           _ (worker-state/set-new-state! replacement)
                           _ (p/resolve! refresh {:id-token "id-a" :access-token "access-a"})
                           result (p/catch token #(-> % ex-data :code))]
                     (is (= :auth-session-changed result))
                     (is (= replacement @worker-state/*state)))))
               (p/catch (fn [error] (is false (str error))))
               (p/finally (fn [] (done)))))))

(deftest refresh-only-config-preserves-tokens-only-for-the-same-session-test
  (let [config {:auth/refresh-token "session-a" :auth/id-token nil :auth/access-token nil}
        refreshed (assoc config :auth/id-token "id-a" :auth/access-token "access-a")]
    (with-redefs [worker-state/*state (atom refreshed)]
      (worker-state/set-new-state! config)
      (is (= refreshed @worker-state/*state))
      (worker-state/set-new-state! (assoc config :auth/refresh-token "session-b"))
      (is (nil? (worker-state/get-id-token)))
      (is (nil? (:auth/access-token @worker-state/*state))))))

(deftest connect-uses-platform-websocket-adapter-test
  (let [platform-map {:runtime :test}
        ws-calls (atom [])
        attach-calls (atom [])]
    (with-redefs [platform/current (fn [] platform-map)
                  platform/websocket-connect (fn [platform' url]
                                               (swap! ws-calls conj {:platform platform' :url url})
                                               (js-obj))
                  db-sync/attach-ws-handlers! (fn [repo _client ws url]
                                                (swap! attach-calls conj {:repo repo :ws ws :url url}))]
      (let [url "wss://example.com/sync/graph-1"
            connected (#'db-sync/connect! test-repo {:repo test-repo} url "token-123")]
        (is (= [{:platform platform-map
                 :url "wss://example.com/sync/graph-1?token=token-123"}]
               @ws-calls))
        (is (= [{:repo test-repo :ws (:ws connected) :url url}] @attach-calls))))))
