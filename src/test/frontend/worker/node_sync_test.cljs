(ns frontend.worker.node-sync-test
  (:require
   [cljs.test :refer [async deftest is]]
   [frontend.worker.platform :as platform]
   [frontend.worker.state :as worker-state]
   [frontend.worker.sync :as db-sync]
   [frontend.worker.sync.auth :as sync-auth]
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

(deftest stop-during-token-refresh-cancels-reconnect-test
  (async done
         (let [previous @worker-state/*db-sync-client
               client (#'db-sync/ensure-client-state! test-repo)
               started (p/deferred)
               refresh (p/deferred)
               connections (atom 0)]
           (reset! worker-state/*db-sync-client client)
           (-> (p/with-redefs [db-sync/<resolve-ws-token (fn []
                                                          (p/resolve! started true)
                                                          refresh)
                               db-sync/connect! (fn [& _] (swap! connections inc))]
                 (let [reconnect (#'db-sync/<reconnect! test-repo client "wss://example.test/sync/1")]
                   (p/let [_ started
                           _ (db-sync/stop!)
                           _ (p/resolve! refresh "new-token")
                           _ reconnect]
                     (is (nil? @worker-state/*db-sync-client))
                     (is (zero? @connections)))))
               (p/catch (fn [error] (is false (str error))))
               (p/finally (fn []
                            (reset! worker-state/*db-sync-client previous)
                            (done)))))))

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
