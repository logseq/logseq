(ns frontend.worker.sync.restart-test
  (:require [cljs.test :refer [async deftest is]]
            [datascript.core :as d]
            [frontend.worker.platform :as platform]
            [frontend.worker.shared-service :as shared-service]
            [frontend.worker.state :as worker-state]
            [frontend.worker.sync :as sync]
            [frontend.worker.sync.client-op :as client-op]
            [frontend.worker.sync.large-title :as large-title]
            [frontend.worker.sync.util :as sync-util]
            [logseq.common.util :as common-util]
            [logseq.db :as ldb]
            [promesa.core :as p]))

(deftest start-reconnects-closed-ws-with-stale-open-state-test
  (async done
         (let [repo "stale-repo"
               graph-id "graph-1"
               prev-client @worker-state/*db-sync-client
               prev-config @worker-state/*db-sync-config
               prev-platform (try
                               (platform/current)
                               (catch :default _ nil))
               scans (atom 0)
               token (atom "first")
               connect-calls (atom 0)
               stale-ws #js {:readyState 3
                              :close (fn [] nil)}
               stale-client {:repo repo
                             :graph-id graph-id
                             :ws stale-ws
                             :ws-state (atom :open)
                             :online-users (atom [])
                             :reconnect (atom {:attempt 0 :timer nil})
                             :stale-kill-timer (atom nil)}]
           (reset! worker-state/*db-sync-config {:ws-url "wss://sync.example.test/sync/%s"})
           (reset! worker-state/*db-sync-client stale-client)
           (platform/set-platform!
            {:env {:runtime :node}
             :storage {}
             :kv {}
             :broadcast {}
             :websocket {:connect (fn [_url]
                                    (swap! connect-calls inc)
                                    #js {:readyState 0
                                         :send (fn [_] nil)
                                         :close (fn [] nil)})}
             :crypto {}
             :timers {}
             :sqlite {}})
           (-> (p/with-redefs [worker-state/get-client-ops-conn (fn [_repo] true)
                               client-op/get-local-tx (fn [_repo] 0)
                               client-op/get-pending-local-tx-count (fn [_repo] 0)
                               client-op/get-unpushed-asset-ops-count (fn [_repo] 0)
                               client-op/get-all-asset-ops (fn [_repo] (swap! scans inc) [])
                               client-op/get-local-checksum (fn [_repo] nil)
                               client-op/get-graph-uuid (fn [_repo] graph-id)
                               client-op/update-graph-uuid (fn [_repo _graph-id] nil)
                               sync-util/get-graph-id (fn [_repo] graph-id)
                               sync-util/auth-token (fn [] @token)
                               sync/<resolve-ws-token (fn [_current?] (p/resolved @token))
                               shared-service/broadcast-to-clients! (fn [& _] nil)]
                 (p/let [_ (sync/start! repo)
                         ws (:ws @worker-state/*db-sync-client)]
                   (is (= 1 @connect-calls) "A stale socket with no retry scheduled reconnects")
                   (set! (.-readyState ws) 1)
                   ((.-onopen ws) #js {})
                   (set! (.-readyState ws) 3)
                   ((.-onclose ws) #js {:code 1006})
                   (p/let [_ @(:asset-queue @worker-state/*db-sync-client)
                           _ (sync/start! repo)]
                     (is (zero? @scans) "Socket open without a server hello must not run the asset queue")
                     (is (= 1 @connect-calls) "Repeated start must respect the scheduled backoff")
                     (reset! token "renewed")
                     (p/let [_ (sync/start! repo)]
                       (is (= 2 @connect-calls) "Fresh credentials allow an immediate reconnect")
                       (sync/stop!)))))
               (p/catch
                (fn [error]
                  (is false (str "unexpected error: " error))))
               (p/finally
                (fn []
                  (reset! worker-state/*db-sync-client prev-client)
                  (reset! worker-state/*db-sync-config prev-config)
                  (when prev-platform
                    (platform/set-platform! prev-platform))
                  (done)))))))

(deftest start-skips-when-client-op-local-tx-is-missing-test
  (async done
         (let [repo "missing-local-tx-repo"
               graph-id "graph-1"
               prev-client @worker-state/*db-sync-client
               prev-config @worker-state/*db-sync-config
               prev-platform (try
                               (platform/current)
                               (catch :default _ nil))
               connect-calls (atom 0)]
           (reset! worker-state/*db-sync-config {:ws-url "wss://sync.example.test/sync/%s"})
           (reset! worker-state/*db-sync-client nil)
           (platform/set-platform!
            {:env {:runtime :node}
             :storage {}
             :kv {}
             :broadcast {}
             :websocket {:connect (fn [_url]
                                    (swap! connect-calls inc)
                                    #js {:readyState 0
                                         :close (fn [] nil)})}
             :crypto {}
             :timers {}
             :sqlite {}})
           (-> (p/with-redefs [worker-state/get-client-ops-conn (fn [_repo] true)
                               client-op/get-local-tx (fn [_repo] nil)
                               client-op/update-local-tx (fn [_repo _tx]
                                                           (throw (js/Error. "must not initialize missing local-tx to 0")))
                               sync-util/get-graph-id (fn [_repo] graph-id)]
                 (sync/start! repo))
               (p/then
                (fn [_]
                  (is (zero? @connect-calls)
                      "start! should wait for valid client-op local-tx instead of syncing from 0")))
               (p/catch
                (fn [error]
                  (is false (str "unexpected error: " error))))
               (p/finally
                (fn []
                  (reset! worker-state/*db-sync-client prev-client)
                  (reset! worker-state/*db-sync-config prev-config)
                  (when prev-platform
                    (platform/set-platform! prev-platform))
                  (done)))))))

(deftest stale-loop-marks-non-open-ws-closed-test
  (let [broadcasts (atom [])
        clear-interval-calls (atom [])
        interval-f* (atom nil)
        original-clear-interval js/clearInterval
        original-set-interval js/setInterval
        prev-client @worker-state/*db-sync-client
        ws #js {:readyState 3
                :close (fn [] nil)}
        client {:repo "stale-repo"
                :graph-id "graph-1"
                :ws ws
                :ws-state (atom :open)
                :inflight (atom [(random-uuid)])
                :online-users (atom [])
                :stale-kill-timer (atom nil)}]
    (set! js/setInterval
          (fn [f _ms]
            (reset! interval-f* f)
            :interval-id))
    (set! js/clearInterval
          (fn [interval-id]
            (swap! clear-interval-calls conj interval-id)))
    (reset! worker-state/*db-sync-client client)
    (with-redefs [shared-service/broadcast-to-clients!
                  (fn [topic payload]
                    (swap! broadcasts conj [topic payload]))]
      (try
        (#'sync/close-stale-ws-loop client ws "wss://sync.example.test/sync/graph-1")
        (@interval-f*)
        (is (= :closed @(:ws-state client)))
        (is (empty? @(:inflight client)))
        (is (= [:interval-id] @clear-interval-calls))
        (is (some #(= :rtc-sync-state (first %)) @broadcasts))
        (finally
          (reset! worker-state/*db-sync-client prev-client)
          (set! js/setInterval original-set-interval)
          (set! js/clearInterval original-clear-interval))))))

(deftest stale-loop-closes-ws-stuck-connecting-test
  ;; A handshake that never completes (e.g. the machine slept mid-connect)
  ;; leaves the socket CONNECTING with no error or close event.
  (let [interval-f* (atom nil)
        now* (atom 1000000)
        close-calls (atom 0)
        original-set-interval js/setInterval
        prev-client @worker-state/*db-sync-client
        prev-platform (try
                        (platform/current)
                        (catch :default _ nil))
        client (assoc (#'sync/ensure-client-state! "stale-repo")
                      :graph-id "graph-1"
                      ;; the previous socket's last message was long ago
                      :last-ws-message-ts (atom 0))]
    (set! js/setInterval
          (fn [f _ms]
            (reset! interval-f* f)
            :interval-id))
    (platform/set-platform!
     {:env {:runtime :node}
      :storage {}
      :kv {}
      :broadcast {}
      :websocket {:connect (fn [_url]
                             #js {:readyState 0
                                  :close (fn [] (swap! close-calls inc))})}
      :crypto {}
      :timers {}
      :sqlite {}})
    (with-redefs [common-util/time-ms (fn [] @now*)]
      (try
        (reset! worker-state/*db-sync-client
                (#'sync/connect! "stale-repo" client "wss://sync.example.test/sync/graph-1" "token"))
        (swap! now* + 30000)
        (@interval-f*)
        (is (zero? @close-calls)
            "a socket that started connecting 30s ago is left alone")
        (swap! now* + 31000)
        (@interval-f*)
        (is (= 1 @close-calls)
            "a socket still connecting after the timeout is closed, so onclose reconnects")
        (finally
          (reset! worker-state/*db-sync-client prev-client)
          (set! js/setInterval original-set-interval)
          (when prev-platform
            (platform/set-platform! prev-platform)))))))

(deftest ws-close-clears-inflight-before-reconnect-test
  (let [broadcasts (atom [])
        original-set-timeout js/setTimeout
        prev-client @worker-state/*db-sync-client
        ws #js {:readyState 3
                :close (fn [] nil)}
        client {:repo "stale-repo"
                :graph-id "graph-1"
                :ws ws
                :ws-state (atom :open)
                :inflight (atom [(random-uuid)])
                :online-users (atom [:user])
                :reconnect (atom {:attempt 0 :timer nil})
                :stale-kill-timer (atom nil)}]
    (set! js/setTimeout
          (fn [_f _ms]
            :timeout-id))
    (reset! worker-state/*db-sync-client client)
    (with-redefs [shared-service/broadcast-to-clients!
                  (fn [topic payload]
                    (swap! broadcasts conj [topic payload]))]
      (try
        (#'sync/attach-ws-handlers! "stale-repo" client ws "wss://sync.example.test/sync/graph-1")
        ((.-onclose ws) #js {})
        (is (= :closed @(:ws-state client)))
        (is (empty? @(:inflight client)))
        (is (empty? @(:online-users client)))
        (is (= :timeout-id (:timer @(:reconnect client))))
        (is (some #(= :rtc-sync-state (first %)) @broadcasts))
        (finally
          (reset! worker-state/*db-sync-client prev-client)
          (set! js/setTimeout original-set-timeout))))))

(deftest large-title-authorization-backoff-test
  (async done
         (let [requests (atom [])
               now (atom 1000)
               original-fetch js/fetch
               opts {:repo "repo" :graph-id "title-graph" :http-base "https://sync.test"
                     :obj {:asset-uuid "title" :asset-type "txt"}
                     :title "large title"
                     :fail-fast-f (fn [tag data] (throw (ex-info (name tag) data)))}
               attempt (fn [f]
                         (-> (f opts)
                             (p/then (fn [_] (is false "Denied transfers must fail")))
                             (p/catch (fn [e] (is (= 403 (:status (ex-data e))))))))]
           (set! js/fetch (fn [_url init]
                            (swap! requests conj (.-method init))
                            (p/resolved #js {:ok false :status 403})))
           (-> (p/with-redefs [common-util/time-ms (fn [] @now)]
                 (p/let [_ (attempt large-title/download-large-title!)
                         _ (attempt large-title/upload-large-title!)]
                   (is (= ["GET"] @requests))
                   (swap! now + 59999)
                   (p/let [_ (attempt large-title/upload-large-title!)]
                     (is (= ["GET"] @requests))
                     (swap! now inc)
                     (p/let [_ (attempt large-title/upload-large-title!)]
                       (is (= ["GET" "PUT"] @requests))))))
               (p/catch (fn [e] (is false (str e))))
               (p/finally (fn [] (set! js/fetch original-fetch) (done)))))))

(defn- title-fixture [n]
  (let [conn (d/create-conn {})
        items (mapv (fn [i]
                      [:db/add i large-title/large-title-object-attr
                       (large-title/large-title-object (str i) "txt")])
                    (range 1 (inc n)))]
    (d/transact! conn items)
    [conn items]))

(deftest denied-large-title-batch-stops-before-requesting-every-file
  (async done
         (let [requests (atom 0)
               [conn items] (title-fixture 80)]
           (-> (large-title/rehydrate-large-titles!
                "repo" {:graph-id "denied-titles" :conn conn :tx-data items
                        :graph-e2ee?-f (constantly false)
                        :download-fn (fn [& _]
                                       (swap! requests inc)
                                       (p/rejected (ex-info "Access denied" {:status 403})))})
               (p/then (fn [_] (is false "Denied title batch must fail")))
               (p/catch (fn [e]
                          (is (= 403 (:status (ex-data e))))
                          (is (<= 1 @requests 10))))
               (p/finally done)))))

(deftest missing-large-title-does-not-block-later-batches
  (async done
         (let [written (atom [])
               [conn items] (title-fixture 11)]
           (-> (p/with-redefs [ldb/transact! (fn [_ [[_ eid]] _] (swap! written conj eid))]
                 (large-title/rehydrate-large-titles!
                  "repo" {:graph-id "missing-title" :conn conn :tx-data items
                          :graph-e2ee?-f (constantly false)
                          :download-fn (fn [_ _ obj _]
                                         (if (= "1" (:asset-uuid obj))
                                           (p/rejected (ex-info "Missing title" {:status 404}))
                                           (p/resolved "title")))}))
               (p/then (fn [_] (is false "Report the missing title")))
               (p/catch (fn [e]
                          (is (= 404 (:status (ex-data e))))
                          (is (= (set (range 2 12)) (set @written)))))
               (p/finally done)))))

(deftest rehydration-preserves-local-edits-and-replaced-references
  (async done
         (let [[conn items] (title-fixture 4)
               calls (atom [])]
           (d/transact! conn [[:db/add 1 :block/title "already restored"]])
           (-> (p/with-redefs [ldb/transact! (fn [c tx _] (d/transact! c tx))]
                 (large-title/rehydrate-large-titles!
                  "repo" {:graph-id "edits" :conn conn :tx-data items
                          :graph-e2ee?-f (constantly false)
                          :download-fn (fn [_ _ obj _]
                                         (swap! calls conj (:asset-uuid obj))
                                         (case (:asset-uuid obj)
                                           "2" (d/transact! conn [[:db/add 2 :block/title "edited"]])
                                           "3" (d/transact! conn [[:db/add 3 large-title/large-title-object-attr
                                                                   (large-title/large-title-object "new" "txt")]])
                                           nil)
                                         (p/resolved "downloaded"))}))
               (p/then (fn [_]
                         (is (= ["2" "3" "4"] @calls))
                         (is (= ["already restored" "edited" nil "downloaded"]
                                (mapv #(:block/title (d/entity @conn %)) (range 1 5))))))
               (p/catch (fn [e] (is false (str e))))
               (p/finally done)))))
