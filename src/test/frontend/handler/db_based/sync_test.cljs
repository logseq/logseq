(ns frontend.handler.db-based.sync-test
  (:require [cljs.test :refer [deftest is async]]
            [clojure.string :as string]
            [frontend.config :as config]
            [frontend.db :as db]
            [frontend.flows :as flows]
            [frontend.context.i18n :refer [t]]
            [frontend.handler.db-based.sync :as db-sync]
            [frontend.handler.notification :as notification]
            [frontend.persist-db :as persist-db]
            [frontend.handler.repo :as repo-handler]
            [frontend.handler.user :as user-handler]
            [frontend.state :as state]
            [frontend.util :as util]
            [lambdaisland.glogi :as log]
            [logseq.db :as ldb]
            [promesa.core :as p]))

(deftest coerce-http-request-does-not-add-client-revision-to-member-request-test
  (is (= {:email "user@example.com"}
         (#'db-sync/coerce-http-request :graph-members/create
                                        {:email "user@example.com"}))))

(deftest remove-member-request-test
  (async done
         (let [called (atom nil)]
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               db-sync/fetch-json (fn [url opts _]
                                                    (reset! called {:url url :opts opts})
                                                    (p/resolved {:ok true}))
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))]
                 (p/let [_ (db-sync/<rtc-remove-member! "graph-1" "user-2")
                         {:keys [url opts]} @called]
                   (is (= "http://base/graphs/graph-1/members/user-2" url))
                   (is (= "DELETE" (:method opts)))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest leave-graph-uses-current-user-test
  (async done
         (let [called (atom nil)]
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               db-sync/fetch-json (fn [url opts _]
                                                    (reset! called {:url url :opts opts})
                                                    (p/resolved {:ok true}))
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               user-handler/user-uuid (fn [] "user-1")]
                 (p/let [_ (db-sync/<rtc-leave-graph! "graph-1")
                         {:keys [url opts]} @called]
                   (is (= "http://base/graphs/graph-1/members/user-1" url))
                   (is (= "DELETE" (:method opts)))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest leave-graph-missing-user-test
  (async done
         (-> (p/with-redefs [user-handler/user-uuid (fn [] nil)]
               (db-sync/<rtc-leave-graph! "graph-1"))
             (p/then (fn [_]
                       (is false "expected rejection")
                       (done)))
             (p/catch (fn [e]
                        (is (= :db-sync/invalid-member (:type (ex-data e))))
                        (done))))))

(deftest rtc-get-users-info-uses-cached-members-test
  (async done
         (let [users-info (:rtc/users-info @state/state)
               users-info-prev @users-info
               fetch-calls (atom 0)]
           (reset! users-info {})
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               db/get-db (fn [] :db)
                               ldb/get-graph-rtc-uuid (fn [_db] "graph-1")
                               state/get-current-repo (fn [] "repo-1")
                               db-sync/fetch-json (fn [url opts _]
                                                    (swap! fetch-calls inc)
                                                    (is (= "http://base/graphs/graph-1/members" url))
                                                    (is (= "GET" (:method opts)))
                                                    (p/resolved {:members [{:user-id "user-1"
                                                                           :role "member"
                                                                           :email "user@example.com"
                                                                           :username "User"}]}))
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))]
                 (p/let [first-result (db-sync/<rtc-get-users-info)
                         second-result (db-sync/<rtc-get-users-info)
                         refreshed-result (db-sync/<rtc-get-users-info true)]
                   (is (= 2 @fetch-calls))
                   (is (= first-result second-result))
                   (is (= first-result refreshed-result))
                   (is (= {"repo-1" first-result} @users-info))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! users-info users-info-prev)
                            (done)))))))

(deftest rtc-create-graph-persists-disabled-e2ee-flag-test
  (async done
         (let [worker-calls (atom [])]
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! worker-calls conj args)
                                                         (p/resolved {:graph-id "graph-1"
                                                                      :graph-e2ee? false}))]
                 (db-sync/<rtc-create-graph! "logseq_db_demo" false))
               (p/then (fn [result]
                         (is (= {:graph-id "graph-1"
                                 :graph-e2ee? false}
                                result))
                         (is (= [[:thread-api/db-sync-create-remote-graph
                                  "logseq_db_demo"
                                  false
                                  true]]
                                @worker-calls))
                         (done)))
               (p/catch (fn [e]
                          (is false (str e))
                          (done)))))))

(deftest rtc-create-graph-defaults-e2ee-enabled-test
  (async done
         (let [worker-calls (atom [])]
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! worker-calls conj args)
                                                         (p/resolved {:graph-id "graph-2"
                                                                      :graph-e2ee? true}))]
                 (db-sync/<rtc-create-graph! "logseq_db_demo"))
               (p/then (fn [result]
                         (is (= {:graph-id "graph-2"
                                 :graph-e2ee? true}
                                result))
                         (is (= [[:thread-api/db-sync-create-remote-graph
                                  "logseq_db_demo"
                                  true
                                  true]]
                                @worker-calls))
                         (done)))
               (p/catch (fn [e]
                          (is false (str e))
                          (done)))))))

(deftest rtc-upload-graph-creates-remote-graph-as-not-ready-test
  (async done
         (let [upload-calls (atom [])
               refresh-calls (atom 0)
               start-calls (atom [])
               state-prev @state/state]
           (swap! state/state assoc
                  :auth/id-token "id-token-1"
                  :auth/access-token "access-token-1"
                  :auth/refresh-token "refresh-token-1"
                  :auth/oauth-token-url "http://oauth/token"
                  :auth/oauth-client-id "client-1")
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               user-handler/user-uuid (fn [] "user-1")
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! upload-calls conj args)
                                                         (p/resolved :ok))
                               db-sync/<get-remote-graphs (fn []
                                                            (swap! refresh-calls inc)
                                                            (p/resolved []))
                               db-sync/<rtc-start! (fn [repo & _]
                                                     (swap! start-calls conj repo)
                                                     (p/resolved :ok))]
                 (db-sync/<rtc-upload-graph! "logseq_db_demo" false))
               (p/then (fn [_]
                         (is (= [:thread-api/sync-app-state
                                  :thread-api/db-sync-upload-graph]
                                (mapv first @upload-calls)))
                         (is (= "refresh-token-1"
                                (:auth/refresh-token (second (first @upload-calls)))))
                         (is (= [:thread-api/db-sync-upload-graph "logseq_db_demo"
                                 {:pending-remote-graph {:user-id "user-1" :window-ms 30000}}]
                                (second @upload-calls))
                             "the worker gets the user and window the graph is pending for")
                         (is (= 1 @refresh-calls))
                         (is (= ["logseq_db_demo"] @start-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! state/state state-prev)
                            (done)))))))

(deftest rtc-download-graph-rejects-while-another-download-is-active-test
  (async done
         (let [state-prev @state/state
               worker-calls (atom [])]
           (swap! state/state assoc
                  :rtc/downloading-graph-uuid "graph-1"
                  :rtc/uploading? false)
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! worker-calls conj args)
                                                         (p/resolved :ok))
                               state/pub-event! (fn [& _] nil)]
                 (db-sync/<rtc-download-graph! "demo-graph" "graph-2" false))
               (p/then (fn [_]
                         (is false "expected rejection")
                         (reset! state/state state-prev)
                         (done)))
               (p/catch (fn [error]
                          (is (= :db-sync/graph-operation-in-progress
                                 (:type (ex-data error))))
                          (is (empty? @worker-calls))
                          (reset! state/state state-prev)
                          (done)))))))

(deftest rtc-download-graph-rejects-while-upload-is-active-test
  (async done
         (let [state-prev @state/state
               worker-calls (atom [])]
           (swap! state/state assoc
                  :rtc/downloading-graph-uuid nil
                  :rtc/uploading? true)
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! worker-calls conj args)
                                                         (p/resolved :ok))
                               state/pub-event! (fn [& _] nil)]
                 (db-sync/<rtc-download-graph! "demo-graph" "graph-1" false))
               (p/then (fn [_]
                         (is false "expected rejection")
                         (reset! state/state state-prev)
                         (done)))
               (p/catch (fn [error]
                          (is (= :db-sync/graph-operation-in-progress
                                 (:type (ex-data error))))
                          (is (empty? @worker-calls))
                          (reset! state/state state-prev)
                          (done)))))))

(deftest rtc-upload-graph-rejects-while-download-is-active-test
  (async done
         (let [state-prev @state/state
               upload-calls (atom [])
               refresh-calls (atom 0)
               start-calls (atom [])]
           (swap! state/state assoc
                  :rtc/downloading-graph-uuid "graph-1"
                  :rtc/uploading? false)
           (-> (p/with-redefs [state/<invoke-db-worker (fn [& args]
                                                         (swap! upload-calls conj args)
                                                         (p/resolved :ok))
                               db-sync/<get-remote-graphs (fn []
                                                            (swap! refresh-calls inc)
                                                            (p/resolved []))
                               db-sync/<rtc-start! (fn [repo & _]
                                                     (swap! start-calls conj repo)
                                                     (p/resolved :ok))]
                 (db-sync/<rtc-upload-graph! "logseq_db_demo" false))
               (p/then (fn [_]
                         (is false "expected rejection")
                         (reset! state/state state-prev)
                         (done)))
               (p/catch (fn [error]
                          (is (= :db-sync/graph-operation-in-progress
                                 (:type (ex-data error))))
                          (is (empty? @upload-calls))
                          (is (zero? @refresh-calls))
                          (is (empty? @start-calls))
                          (reset! state/state state-prev)
                          (done)))))))

(deftest rtc-create-graph-and-start-sync-does-not-upload-snapshot-test
  (async done
         (let [create-calls (atom [])
               refresh-calls (atom 0)
               start-calls (atom [])
               upload-calls (atom [])
               state-prev @state/state]
           (-> (p/with-redefs [db-sync/<rtc-create-graph! (fn [repo graph-e2ee? & [graph-ready-for-use?]]
                                                            (swap! create-calls conj [repo graph-e2ee? graph-ready-for-use?])
                                                            (p/resolved {:graph-id "graph-4"
                                                                         :graph-name "demo"
                                                                         :graph-e2ee? true
                                                                         :graph-ready-for-use? true}))
                               db-sync/<get-remote-graphs (fn []
                                                            (swap! refresh-calls inc)
                                                            (p/resolved []))
                               repo-handler/refresh-repos! (fn [] (p/resolved nil))
                               db-sync/<rtc-start! (fn [repo & _]
                                                     (swap! start-calls conj repo)
                                                     (p/resolved :ok))
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! upload-calls conj args)
                                                         (p/resolved :ok))]
                 (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true))
               (p/then (fn [_]
                         (is (= [["logseq_db_demo" true true]] @create-calls))
                         (is (= 1 @refresh-calls))
                         (is (= ["logseq_db_demo"] @start-calls))
                         (is (empty? @upload-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! state/state state-prev)
                            (done)))))))

(defn- <run-create-graph-and-start-sync-with-remote-lists!
  "Runs `<rtc-create-graph-and-start-sync!` for logseq_db_demo through the real
  `<get-remote-graphs` and `<rtc-start!`. Each `GET /graphs` answers with the
  next of `remote-lists`. Resolves to what happened."
  [remote-lists]
  (let [worker-calls (atom [])
        list-calls (atom 0)
        repo-refreshes (atom 0)]
    (p/with-redefs [db-sync/http-base (fn [] "http://base")
                    user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                (resolve true))
                    user-handler/user-uuid (fn [] "user-1")
                    db-sync/<rtc-create-graph! (fn [_repo graph-e2ee? & _]
                                                 (p/resolved {:graph-id "graph-new"
                                                              :graph-name "demo"
                                                              :schema-version "65"
                                                              :graph-e2ee? graph-e2ee?
                                                              :graph-ready-for-use? true}))
                    db-sync/fetch-json (fn [url opts _]
                                         (is (= "http://base/graphs" url))
                                         (is (= "GET" (:method opts)))
                                         (let [graphs (nth remote-lists @list-calls (last remote-lists))]
                                           (swap! list-calls inc)
                                           (p/resolved {:graphs graphs
                                                        :user-rsa-keys-exists? true})))
                    repo-handler/refresh-repos! (fn []
                                                  (swap! repo-refreshes inc)
                                                  (p/resolved nil))
                    state/<invoke-db-worker (fn [& args]
                                              (swap! worker-calls conj (vec args))
                                              (p/resolved :ok))]
      (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
              result {:graphs-after-create (state/get-rtc-graphs)
                      :should-start? (#'db-sync/should-start-rtc? "logseq_db_demo")
                      :worker-ops (mapv first @worker-calls)
                      :list-calls @list-calls
                      :repo-refreshes @repo-refreshes}
              ;; The next list refresh, once the list has caught up
              _ (db-sync/<get-remote-graphs)]
        (assoc result :graphs-after-refresh (state/get-rtc-graphs))))))

(def ^:private listed-new-graph
  "The created graph as `GET /graphs` returns it once the list has caught up"
  {:graph-id "graph-new"
   :graph-name "demo"
   :schema-version "65"
   :graph-e2ee? true
   :graph-ready-for-use? true
   :role "manager"
   :invited-by "user-1"
   :created-at 100
   :updated-at 100})

(def ^:private listed-other-graph
  {:graph-id "graph-other"
   :graph-name "other"
   :schema-version "65"
   :graph-e2ee? false
   :graph-ready-for-use? true
   :role "member"
   :invited-by "user-2"
   :created-at 1
   :updated-at 2})

(deftest rtc-create-graph-and-start-sync-starts-sync-when-remote-list-lags-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state]
           (reset! state/*db-worker :worker)
           (swap! state/state assoc :rtc/uploading? false :rtc/graphs [])
           (-> (<run-create-graph-and-start-sync-with-remote-lists!
                ;; The first list after create lacks the new graph; the next has it
                [[listed-other-graph]
                 [listed-new-graph listed-other-graph]])
               (p/then (fn [{:keys [graphs-after-create graphs-after-refresh should-start?
                                    worker-ops list-calls repo-refreshes]}]
                         (let [new-graphs (filter #(= "graph-new" (:GraphUUID %)) graphs-after-create)
                               listed-entry (some #(when (= "graph-new" (:GraphUUID %)) %)
                                                  graphs-after-refresh)]
                           (is (= 1 list-calls) "create refetches the list once")
                           (is (true? should-start?))
                           (is (= [:thread-api/sync-app-state :thread-api/db-sync-start] worker-ops)
                               "sync starts and isn't stopped")
                           (is (= 1 (count new-graphs)) "exactly one entry for the created graph")
                           (is (= ["graph-new" "graph-other"] (mapv :GraphUUID graphs-after-create))
                               "the listed graphs are kept")
                           (is (= (dissoc listed-entry :created-at :updated-at)
                                  (dissoc (first new-graphs) :created-at :updated-at))
                               "the entry from the create result has the shape the list gives it")
                           (is (number? (:created-at (first new-graphs))))
                           (is (= 2 repo-refreshes) "repos are refreshed after the entry is added")
                           (is (= ["graph-new" "graph-other"] (mapv :GraphUUID graphs-after-refresh))
                               "the next list refresh replaces the entry, no duplicate"))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(deftest rtc-create-graph-and-start-sync-keeps-listed-graph-without-duplicate-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state]
           (reset! state/*db-worker :worker)
           (swap! state/state assoc :rtc/uploading? false :rtc/graphs [])
           (-> (<run-create-graph-and-start-sync-with-remote-lists!
                ;; The first list after create already has the new graph
                [[listed-new-graph listed-other-graph]])
               (p/then (fn [{:keys [graphs-after-create should-start? worker-ops repo-refreshes]}]
                         (is (true? should-start?))
                         (is (= [:thread-api/sync-app-state :thread-api/db-sync-start] worker-ops))
                         (is (= ["graph-new" "graph-other"] (mapv :GraphUUID graphs-after-create))
                             "exactly one entry for the created graph")
                         (is (= 100 (:created-at (first graphs-after-create)))
                             "the listed entry is kept as the server gave it")
                         (is (= 1 repo-refreshes) "only the list refresh refreshes repos")
                         (is (empty? (:rtc/pending-remote-graphs @state/state))
                             "the list already has the graph, so it isn't pending")))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(defn- <run-upload-graph-with-remote-lists!
  "Runs `<rtc-upload-graph!` for logseq_db_demo through the real
  `<get-remote-graphs` and `<rtc-start!`. The worker's upload resolves to
  `uploaded`, or gives `(uploaded)` when it's a fn, and each `GET /graphs`
  answers with the next of `remote-lists`. The logged-in user is user-1, or the
  value of `*user`. Resolves to what happened."
  [uploaded remote-lists & [{:keys [*user] :or {*user (atom "user-1")}}]]
  (let [worker-calls (atom [])
        list-calls (atom 0)
        repo-refreshes (atom 0)
        notifications (atom [])]
    (p/with-redefs [db-sync/http-base (fn [] "http://base")
                    user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                (resolve true))
                    user-handler/user-uuid (fn [] @*user)
                    db-sync/fetch-json (fn [url opts _]
                                         (is (= "http://base/graphs" url))
                                         (is (= "GET" (:method opts)))
                                         (let [graphs (nth remote-lists @list-calls (last remote-lists))]
                                           (swap! list-calls inc)
                                           (p/resolved {:graphs graphs
                                                        :user-rsa-keys-exists? true})))
                    repo-handler/refresh-repos! (fn []
                                                  (swap! repo-refreshes inc)
                                                  (p/resolved nil))
                    state/<invoke-db-worker (fn [& args]
                                              (swap! worker-calls conj (vec args))
                                              (if (= :thread-api/db-sync-upload-graph (first args))
                                                (if (fn? uploaded) (uploaded) (p/resolved uploaded))
                                                (p/resolved :ok)))
                    notification/show! (fn [& args]
                                         (swap! notifications conj (vec args)))]
      (p/let [{upload-error :error} (-> (db-sync/<rtc-upload-graph! "logseq_db_demo" true)
                                        (p/then (constantly nil))
                                        ;; a handler returning an error rejects with it
                                        (p/catch (fn [error] {:error error})))]
        {:upload-error upload-error
         :graphs-after-upload (state/get-rtc-graphs)
         :should-start? (#'db-sync/should-start-rtc? "logseq_db_demo")
         :worker-ops (mapv first @worker-calls)
         :list-calls @list-calls
         :repo-refreshes @repo-refreshes
         :notifications @notifications}))))

(def ^:private uploaded-new-graph
  "What the worker's upload resolves to once the last snapshot batch is accepted"
  {:graph-id "graph-new"
   :graph-name "demo"
   :schema-version "65"
   :graph-e2ee? true
   :graph-ready-for-use? true})

(def ^:private upload-worker-ops
  [:thread-api/sync-app-state
   :thread-api/db-sync-upload-graph
   :thread-api/sync-app-state
   :thread-api/db-sync-start])

(deftest rtc-upload-graph-starts-sync-when-remote-list-lacks-graph-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state]
           (reset! state/*db-worker :worker)
           (swap! state/state assoc :rtc/uploading? false :rtc/graphs [])
           (-> (<run-upload-graph-with-remote-lists!
                uploaded-new-graph
                ;; The list after upload lacks the uploaded graph
                [[listed-other-graph]])
               (p/then (fn [{:keys [graphs-after-upload should-start? worker-ops list-calls repo-refreshes]}]
                         (let [new-graphs (filter #(= "graph-new" (:GraphUUID %)) graphs-after-upload)]
                           (is (= 1 list-calls) "upload refetches the list once")
                           (is (true? should-start?))
                           (is (= upload-worker-ops worker-ops) "sync starts and isn't stopped")
                           (is (= ["graph-new" "graph-other"] (mapv :GraphUUID graphs-after-upload))
                               "exactly one entry for the uploaded graph, the listed graphs are kept")
                           (is (= (dissoc (#'db-sync/remote-graph-entry listed-new-graph)
                                          :created-at :updated-at)
                                  (dissoc (first new-graphs) :created-at :updated-at))
                               "the entry from the upload result has the shape the list gives it")
                           (is (= 2 repo-refreshes) "repos are refreshed after the entry is added"))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(deftest rtc-upload-graph-marks-listed-graph-ready-for-use-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state]
           (reset! state/*db-worker :worker)
           (swap! state/state assoc :rtc/uploading? false :rtc/graphs [])
           (-> (<run-upload-graph-with-remote-lists!
                uploaded-new-graph
                ;; The list after upload has the graph but still says it isn't ready
                [[(assoc listed-new-graph :graph-ready-for-use? false) listed-other-graph]])
               (p/then (fn [{:keys [graphs-after-upload should-start? worker-ops repo-refreshes]}]
                         (is (true? should-start?))
                         (is (= upload-worker-ops worker-ops) "sync starts and isn't stopped")
                         (is (= ["graph-new" "graph-other"] (mapv :GraphUUID graphs-after-upload))
                             "exactly one entry for the uploaded graph")
                         (is (= (#'db-sync/remote-graph-entry listed-new-graph)
                                (first graphs-after-upload))
                             "the listed entry is kept, now ready for use")
                         (is (true? (:graph-ready-for-use? (second graphs-after-upload)))
                             "other graphs are unchanged")
                         (is (= 2 repo-refreshes) "repos are refreshed after the flag is set")))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(deftest rtc-upload-graph-keeps-listed-graph-without-duplicate-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state]
           (reset! state/*db-worker :worker)
           (swap! state/state assoc :rtc/uploading? false :rtc/graphs [])
           (-> (<run-upload-graph-with-remote-lists!
                uploaded-new-graph
                ;; The list after upload already has the graph, ready for use
                [[listed-new-graph listed-other-graph]])
               (p/then (fn [{:keys [graphs-after-upload should-start? worker-ops repo-refreshes]}]
                         (is (true? should-start?))
                         (is (= upload-worker-ops worker-ops))
                         (is (= [(#'db-sync/remote-graph-entry listed-new-graph)
                                 (#'db-sync/remote-graph-entry listed-other-graph)]
                                graphs-after-upload)
                             "the listed entries are kept as the server gave them")
                         (is (= 1 repo-refreshes) "only the list refresh refreshes repos")
                         (is (empty? (:rtc/pending-remote-graphs @state/state))
                             "the list already has the graph ready, so it isn't pending")))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(defn- <worker-call-failing-with
  "What `state/<invoke-db-worker` gives for a worker call that failed with `error`,
  as the browser's wrapped worker does: it reads the worker's transit answer, the
  error, in a `p/let`, which rejects with it"
  [error]
  (p/let [answer (p/resolved (ldb/write-transit-str error))]
    (ldb/read-transit-str answer)))

(def ^:private aes-key-retry-gave-up
  (ex-info "graph aes-key still forbidden after create"
           {:code :db-sync/pending-graph-aes-key-forbidden
            :graph-id "graph-new"
            :attempts 11
            :elapsed-ms 28950
            :status 403
            :url "http://base/e2ee/graphs/graph-new/aes-key"}))

(deftest rtc-upload-graph-shows-upload-failed-when-aes-key-retry-gives-up-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state]
           (reset! state/*db-worker :worker)
           (swap! state/state assoc :rtc/uploading? false :rtc/graphs [] :rtc/pending-remote-graphs {})
           (-> (<run-upload-graph-with-remote-lists! #(<worker-call-failing-with aes-key-retry-gave-up)
                                                     [[listed-other-graph]])
               (p/then (fn [{:keys [upload-error graphs-after-upload should-start? worker-ops notifications]}]
                         (is (= [[(t :sync/something-wrong) :error]] notifications)
                             "the user is told the upload failed")
                         (is (= :db-sync/pending-graph-aes-key-forbidden (:code (ex-data upload-error)))
                             "the upload still fails as before")
                         (is (= [:thread-api/sync-app-state :thread-api/db-sync-upload-graph] worker-ops)
                             "nothing more is started")
                         (is (empty? graphs-after-upload))
                         (is (false? should-start?))
                         (is (false? (:rtc/uploading? @state/state)))
                         (is (empty? (:rtc/pending-remote-graphs @state/state)))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(deftest rtc-upload-graph-aes-key-retry-gives-up-shows-nothing-to-another-user-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state]
           (reset! state/*db-worker :worker)
           (-> (reduce (fn [acc user-after]
                         (p/let [outcomes acc
                                 _ (swap! state/state assoc :rtc/uploading? false :rtc/graphs [])
                                 *user (atom "user-1")
                                 outcome (<run-upload-graph-with-remote-lists!
                                          ;; user-1 logs out, or user-2 logs in, before
                                          ;; the worker's give-up reaches the app
                                          #(do (reset! *user user-after)
                                               (<worker-call-failing-with aes-key-retry-gave-up))
                                          [[listed-other-graph]]
                                          {:*user *user})]
                           (conj outcomes [user-after outcome])))
                       (p/resolved [])
                       [nil "user-2"])
               (p/then (fn [outcomes]
                         (doseq [[user-after {:keys [upload-error notifications]}] outcomes]
                           (is (= :db-sync/pending-graph-aes-key-forbidden (:code (ex-data upload-error)))
                               (str "the upload still fails: " user-after))
                           (is (empty? notifications)
                               (str "user-1's upload failing isn't shown: " user-after)))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(deftest rtc-upload-graph-other-failures-show-nothing-as-before-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state
               failures [;; a 403 that isn't a pending graph's
                         (ex-info "db-sync request failed"
                                  {:status 403
                                   :url "http://base/e2ee/graphs/graph-new/aes-key"
                                   :body {:error "forbidden"}})
                         (ex-info "db-sync request failed"
                                  {:status 500
                                   :url "http://base/graphs"
                                   :body {:error "failed"}})
                         (ex-info "remote graph already exists; delete it before uploading again"
                                  {:code :db-sync/graph-already-exists})]]
           (reset! state/*db-worker :worker)
           (-> (reduce (fn [acc failure]
                         (p/let [outcomes acc
                                 _ (swap! state/state assoc :rtc/uploading? false :rtc/graphs [])
                                 outcome (<run-upload-graph-with-remote-lists! #(<worker-call-failing-with failure)
                                                                               [[listed-other-graph]])]
                           (conj outcomes [failure outcome])))
                       (p/resolved [])
                       failures)
               (p/then (fn [outcomes]
                         (doseq [[failure {:keys [upload-error notifications]}] outcomes]
                           (is (= (ex-data failure) (ex-data upload-error))
                               (str "the upload fails as before: " (ex-message failure)))
                           (is (empty? notifications) (ex-message failure)))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(defn- <with-remote-graph-list-and-clock!
  "Calls `(f)` with `GET /graphs` answering with the graphs in `*remote-list`, the
  clock (`util/time-ms`) at `*now`, the logged-in user's id at `*user-id`,
  `DELETE /graphs/:id` succeeding, create and upload resolving to graph-new, and
  the log messages collected in `*logs`."
  [{:keys [*remote-list *now *user-id *logs]} f]
  (p/with-redefs [db-sync/http-base (fn [] "http://base")
                  user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                              (resolve true))
                  user-handler/user-uuid (fn [] @*user-id)
                  util/time-ms (fn [] @*now)
                  db-sync/<rtc-create-graph! (fn [& _] (p/resolved uploaded-new-graph))
                  db-sync/fetch-json (fn [url opts _]
                                       (if (= "DELETE" (:method opts))
                                         (p/resolved {:graph-id (last (string/split url #"/"))
                                                      :deleted true})
                                         (p/resolved {:graphs @*remote-list
                                                      :user-rsa-keys-exists? true})))
                  repo-handler/refresh-repos! (fn [] (p/resolved nil))
                  state/<invoke-db-worker (fn [& args]
                                            (p/resolved
                                             (if (= :thread-api/db-sync-upload-graph (first args))
                                               uploaded-new-graph
                                               :ok)))
                  log/log (fn
                            ([_name level message] (swap! *logs conj [level message]))
                            ([_name level message _exception] (swap! *logs conj [level message])))]
    (f)))

(defn- logged
  [logs k]
  (keep (fn [[level message]] (when-let [data (get message k)] [level data])) logs))

(defn- graph-ids
  [graphs]
  (mapv :GraphUUID graphs))

(defn- login-user
  "`flows/*current-login-user` for a logged-in user"
  [user-id]
  {:email (str user-id "@example.com") :sub user-id :cognito:username user-id})

(defn- <with-pending-remote-graph-test-state!
  "Runs `(f clock)` against fresh `:rtc/graphs` state, with user-1 logged in, and
  restores the state after. `clock` holds `*remote-list`, `*now`, `*user-id` and
  `*logs` for `<with-remote-graph-list-and-clock!`."
  [f]
  (let [worker-prev @state/*db-worker
        login-user-prev @flows/*current-login-user
        state-prev @state/state
        clock {:*remote-list (atom [listed-other-graph])
               :*now (atom 1000000)
               :*user-id (atom "user-1")
               :*logs (atom [])}]
    (reset! state/*db-worker :worker)
    (swap! state/state assoc :rtc/uploading? false :rtc/graphs [] :rtc/pending-remote-graphs {})
    (reset! flows/*current-login-user (login-user "user-1"))
    (-> (f clock)
        (p/catch (fn [e]
                   (is false (str e))))
        (p/finally (fn []
                     (reset! state/*db-worker worker-prev)
                     (if (some? login-user-prev)
                       (reset! flows/*current-login-user login-user-prev)
                       ;; nil, the value before any login, doesn't pass the validator
                       (set! (.-state flows/*current-login-user) nil))
                     (reset! state/state state-prev))))))

(defn- log-in!
  "What logging in as `user-id` does to the logged-in user, or logging out for nil"
  [{:keys [*user-id]} user-id]
  (reset! *user-id user-id)
  (reset! flows/*current-login-user (if user-id (login-user user-id) :logout)))

(deftest stale-list-refresh-keeps-created-graph-within-window-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*now *logs] :as clock}]
                (p/let [{:keys [graphs-5s graphs-29s should-start?]}
                        (<with-remote-graph-list-and-clock!
                         clock
                         (fn []
                           ;; Create at t=0; every list until t=29.999 s lacks the graph
                           (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                   _ (reset! *now 1005000)
                                   graphs-5s (db-sync/<get-remote-graphs)
                                   _ (reset! *now 1029999)
                                   graphs-29s (db-sync/<get-remote-graphs)]
                             {:graphs-5s graphs-5s
                              :graphs-29s graphs-29s
                              :should-start? (#'db-sync/should-start-rtc? "logseq_db_demo")})))]
                  (is (= ["graph-new" "graph-other"] (graph-ids graphs-5s))
                      "a stale refresh 5 s after create keeps the created graph, once")
                  (is (= ["graph-new" "graph-other"] (graph-ids graphs-29s))
                      "and so does one just inside the 30 s window")
                  (is (= graphs-29s (state/get-rtc-graphs)))
                  (is (= (#'db-sync/remote-graph-entry
                          (assoc listed-new-graph :created-at 1000000 :updated-at 1000000))
                         (first graphs-29s))
                      "the kept entry is the one built from the create result")
                  (is (true? should-start?))
                  (is (= ["graph-new"] (keys (:rtc/pending-remote-graphs @state/state))))
                  (is (= [[:info {:graph-id "graph-new" :elapsed-ms 5000 :listed? false}]
                          [:info {:graph-id "graph-new" :elapsed-ms 29999 :listed? false}]]
                         (logged @*logs :db-sync/keep-pending-remote-graph)))
                  (is (empty? (logged @*logs :db-sync/drop-pending-remote-graph))))))
             (p/finally done))))

(deftest list-refresh-replaces-pending-graph-once-server-lists-it-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*remote-list *now *logs] :as clock}]
                (p/let [graphs (<with-remote-graph-list-and-clock!
                                clock
                                (fn []
                                  (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                          _ (reset! *now 1002000)
                                          _ (reset! *remote-list [listed-new-graph listed-other-graph])]
                                    (db-sync/<get-remote-graphs))))]
                  (is (= ["graph-new" "graph-other"] (graph-ids graphs)) "no duplicate")
                  (is (= (#'db-sync/remote-graph-entry listed-new-graph) (first graphs))
                      "the server's entry replaces the one from the create result")
                  (is (empty? (:rtc/pending-remote-graphs @state/state))
                      "the graph is no longer pending")
                  (is (empty? (logged @*logs :db-sync/keep-pending-remote-graph)))
                  (is (empty? (logged @*logs :db-sync/drop-pending-remote-graph))))))
             (p/finally done))))

(deftest stale-list-refresh-drops-pending-graph-after-window-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*now *logs] :as clock}]
                (p/let [{:keys [graphs-30s graphs-31s]}
                        (<with-remote-graph-list-and-clock!
                         clock
                         (fn []
                           ;; The list still lacks the graph 30 s after create
                           (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                   _ (reset! *now 1030000)
                                   graphs-30s (db-sync/<get-remote-graphs)
                                   _ (reset! *now 1031000)
                                   graphs-31s (db-sync/<get-remote-graphs)]
                             {:graphs-30s graphs-30s
                              :graphs-31s graphs-31s})))]
                  (is (= ["graph-other"] (graph-ids graphs-30s))
                      "30 s after create, a list that lacks the graph drops it")
                  (is (= ["graph-other"] (graph-ids graphs-31s)))
                  (is (empty? (:rtc/pending-remote-graphs @state/state)))
                  (is (= [[:warn {:graph-id "graph-new" :elapsed-ms 30000 :listed? false}]]
                         (logged @*logs :db-sync/drop-pending-remote-graph))
                      "the drop is logged once, with the graph id and the elapsed time"))))
             (p/finally done))))

(deftest stale-list-refresh-does-not-keep-deleted-graph-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*now] :as clock}]
                (p/let [graphs (<with-remote-graph-list-and-clock!
                                clock
                                (fn []
                                  (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                          _ (reset! *now 1003000)
                                          _ (db-sync/<rtc-delete-graph! "graph-new" "65")
                                          _ (reset! *now 1004000)]
                                    (db-sync/<get-remote-graphs))))]
                  (is (= ["graph-other"] (graph-ids graphs))
                      "a graph deleted inside the window isn't kept")
                  (is (empty? (:rtc/pending-remote-graphs @state/state))))))
             (p/finally done))))

(deftest stale-list-refresh-keeps-uploaded-graph-ready-within-window-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*remote-list *now] :as clock}]
                (let [listed-not-ready (assoc listed-new-graph :graph-ready-for-use? false)]
                  (reset! *remote-list [listed-not-ready listed-other-graph])
                  (p/let [{:keys [graphs-3s graphs-4s]}
                          (<with-remote-graph-list-and-clock!
                           clock
                           (fn []
                             ;; Upload at t=0; the list says not ready until t=4 s
                             (p/let [_ (db-sync/<rtc-upload-graph! "logseq_db_demo" true)
                                     _ (reset! *now 1003000)
                                     graphs-3s (db-sync/<get-remote-graphs)
                                     _ (reset! *now 1004000)
                                     _ (reset! *remote-list [listed-new-graph listed-other-graph])
                                     graphs-4s (db-sync/<get-remote-graphs)]
                               {:graphs-3s graphs-3s
                                :graphs-4s graphs-4s})))]
                    (is (= ["graph-new" "graph-other"] (graph-ids graphs-3s)))
                    (is (= (#'db-sync/remote-graph-entry listed-new-graph) (first graphs-3s))
                        "a stale refresh keeps the uploaded graph ready for use")
                    (is (= (#'db-sync/remote-graph-entry listed-new-graph) (first graphs-4s)))
                    (is (empty? (:rtc/pending-remote-graphs @state/state))
                        "once the server lists it ready, it's no longer pending")))))
             (p/finally done))))

(deftest stale-list-refresh-does-not-resurrect-graph-listed-at-create-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*remote-list *now] :as clock}]
                ;; The list right after create already has the graph, ready for use
                (reset! *remote-list [listed-new-graph listed-other-graph])
                (p/let [{:keys [pending-after-create graphs]}
                        (<with-remote-graph-list-and-clock!
                         clock
                         (fn []
                           (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                   pending-after-create (:rtc/pending-remote-graphs @state/state)
                                   ;; Then the graph is deleted elsewhere
                                   _ (reset! *now 1002000)
                                   _ (reset! *remote-list [listed-other-graph])
                                   graphs (db-sync/<get-remote-graphs)]
                             {:pending-after-create pending-after-create
                              :graphs graphs})))]
                  (is (empty? pending-after-create)
                      "a graph the list already has isn't pending")
                  (is (= ["graph-other"] (graph-ids graphs))
                      "a later list that lacks the graph doesn't bring it back"))))
             (p/finally done))))

(deftest logout-clears-pending-remote-graphs-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*now *logs] :as clock}]
                (p/let [{:keys [pending-before pending-after-logout graphs]}
                        (<with-remote-graph-list-and-clock!
                         clock
                         (fn []
                           (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                   pending-before (:rtc/pending-remote-graphs @state/state)
                                   _ (reset! *now 1002000)
                                   _ (log-in! clock nil)
                                   pending-after-logout (:rtc/pending-remote-graphs @state/state)
                                   ;; user-2 logs in inside the window; the list lags
                                   _ (log-in! clock "user-2")
                                   graphs (db-sync/<get-remote-graphs)]
                             {:pending-before pending-before
                              :pending-after-logout pending-after-logout
                              :graphs graphs})))]
                  (is (= ["graph-new"] (keys pending-before)))
                  (is (= {} pending-after-logout) "logout clears all pending graphs")
                  (is (= ["graph-other"] (graph-ids graphs))
                      "the next user doesn't get the graph")
                  (is (= [[:info {:graph-ids ["graph-new"] :reason :logout}]]
                         (logged @*logs :db-sync/clear-pending-remote-graphs))))))
             (p/finally done))))

(deftest account-switch-clears-pending-remote-graphs-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*now *logs] :as clock}]
                (p/let [{:keys [pending-after-switch graphs]}
                        (<with-remote-graph-list-and-clock!
                         clock
                         (fn []
                           (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                   _ (reset! *now 1002000)
                                   ;; user-2 logs in without a logout in between
                                   _ (log-in! clock "user-2")
                                   pending-after-switch (:rtc/pending-remote-graphs @state/state)
                                   graphs (db-sync/<get-remote-graphs)]
                             {:pending-after-switch pending-after-switch
                              :graphs graphs})))]
                  (is (= {} pending-after-switch) "an account switch clears all pending graphs")
                  (is (= ["graph-other"] (graph-ids graphs))
                      "the next user doesn't get the graph")
                  (is (= [[:info {:graph-ids ["graph-new"] :reason :user-changed}]]
                         (logged @*logs :db-sync/clear-pending-remote-graphs))))))
             (p/finally done))))

(deftest token-refresh-keeps-pending-remote-graphs-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*now *logs] :as clock}]
                (p/let [graphs (<with-remote-graph-list-and-clock!
                                clock
                                (fn []
                                  (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                          _ (reset! *now 1002000)
                                          ;; A token refresh sets the same user again
                                          _ (log-in! clock "user-1")]
                                    (db-sync/<get-remote-graphs))))]
                  (is (= ["graph-new" "graph-other"] (graph-ids graphs))
                      "the graph is still kept for the same user")
                  (is (empty? (logged @*logs :db-sync/clear-pending-remote-graphs))))))
             (p/finally done))))

(deftest stale-list-refresh-does-not-keep-another-users-pending-graph-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*user-id *now *logs] :as clock}]
                (p/let [{:keys [graphs-other-user graphs-same-user]}
                        (<with-remote-graph-list-and-clock!
                         clock
                         (fn []
                           (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                   _ (reset! *now 1002000)
                                   ;; The tokens change to user-2's without a login user
                                   ;; change, so the pending graph isn't cleared
                                   _ (reset! *user-id "user-2")
                                   graphs-other-user (db-sync/<get-remote-graphs)
                                   _ (reset! *user-id "user-1")
                                   graphs-same-user (db-sync/<get-remote-graphs)]
                             {:graphs-other-user graphs-other-user
                              :graphs-same-user graphs-same-user})))]
                  (is (= ["graph-other"] (graph-ids graphs-other-user))
                      "another user's pending graph isn't kept")
                  (is (= ["graph-other"] (graph-ids graphs-same-user))
                      "and it's forgotten, not just hidden")
                  (is (empty? (:rtc/pending-remote-graphs @state/state)))
                  (is (= [[:info {:graph-id "graph-new" :reason :user-changed}]]
                         (logged @*logs :db-sync/forget-pending-remote-graph))))))
             (p/finally done))))

(deftest stale-list-refresh-does-not-keep-pending-graph-without-user-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*user-id *now] :as clock}]
                (p/let [graphs (<with-remote-graph-list-and-clock!
                                clock
                                (fn []
                                  (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                          _ (reset! *now 1002000)
                                          ;; The tokens are cleared without a logout
                                          _ (reset! *user-id nil)]
                                    (db-sync/<get-remote-graphs))))]
                  (is (= ["graph-other"] (graph-ids graphs)))
                  (is (empty? (:rtc/pending-remote-graphs @state/state))))))
             (p/finally done))))

(deftest create-finishing-after-logout-does-not-add-graph-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*now *logs] :as clock}]
                (p/let [{:keys [graphs-after-create pending-after-create graphs]}
                        (<with-remote-graph-list-and-clock!
                         clock
                         (fn []
                           (p/with-redefs [db-sync/<rtc-create-graph!
                                           (fn [& _]
                                             ;; user-1 logs out and user-2 logs in
                                             ;; while the create is in flight
                                             (log-in! clock nil)
                                             (log-in! clock "user-2")
                                             (p/resolved uploaded-new-graph))]
                             (p/let [_ (db-sync/<rtc-create-graph-and-start-sync! "logseq_db_demo" true)
                                     graphs-after-create (state/get-rtc-graphs)
                                     pending-after-create (:rtc/pending-remote-graphs @state/state)
                                     _ (reset! *now 1002000)
                                     graphs (db-sync/<get-remote-graphs)]
                               {:graphs-after-create graphs-after-create
                                :pending-after-create pending-after-create
                                :graphs graphs}))))]
                  (is (= ["graph-other"] (graph-ids graphs-after-create))
                      "the create result isn't added for the next user")
                  (is (= {} pending-after-create) "nothing is pending for the next user")
                  (is (= ["graph-other"] (graph-ids graphs)))
                  (is (= [[:info {:graph-id "graph-new" :reason :user-changed}]]
                         (logged @*logs :db-sync/skip-add-created-graph-to-remote-graphs))))))
             (p/finally done))))

(deftest upload-finishing-after-account-switch-does-not-add-graph-test
  (async done
         (-> (<with-pending-remote-graph-test-state!
              (fn [{:keys [*now *logs] :as clock}]
                (p/let [{:keys [graphs-after-upload pending-after-upload graphs]}
                        (<with-remote-graph-list-and-clock!
                         clock
                         (fn []
                           (p/with-redefs [state/<invoke-db-worker
                                           (fn [& args]
                                             (when (= :thread-api/db-sync-upload-graph (first args))
                                               ;; user-2 logs in while the upload is in flight
                                               (log-in! clock "user-2"))
                                             (p/resolved
                                              (if (= :thread-api/db-sync-upload-graph (first args))
                                                uploaded-new-graph
                                                :ok)))]
                             (p/let [_ (db-sync/<rtc-upload-graph! "logseq_db_demo" true)
                                     graphs-after-upload (state/get-rtc-graphs)
                                     pending-after-upload (:rtc/pending-remote-graphs @state/state)
                                     _ (reset! *now 1002000)
                                     graphs (db-sync/<get-remote-graphs)]
                               {:graphs-after-upload graphs-after-upload
                                :pending-after-upload pending-after-upload
                                :graphs graphs}))))]
                  (is (= ["graph-other"] (graph-ids graphs-after-upload))
                      "the upload result isn't added for the next user")
                  (is (= {} pending-after-upload) "nothing is pending for the next user")
                  (is (= ["graph-other"] (graph-ids graphs)))
                  (is (= [[:info {:graph-id "graph-new" :reason :user-changed}]]
                         (logged @*logs :db-sync/skip-add-created-graph-to-remote-graphs))))))
             (p/finally done))))

(deftest rtc-start-skips-while-graph-upload-is-active-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state
               calls (atom [])]
           (reset! state/*db-worker :worker)
           (swap! state/state assoc
                  :rtc/uploading? true
                  :rtc/loading-graphs? false)
           (-> (p/with-redefs [state/get-rtc-graphs (fn [] [{:url "demo-graph"}])
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! calls conj args)
                                                         (p/resolved :ok))]
                 (db-sync/<rtc-start! "demo-graph"))
               (p/then (fn [_]
                         (is (not-any? #(= :thread-api/db-sync-start (first %)) @calls))
                         (is (some #(= :thread-api/db-sync-stop (first %)) @calls))))
               (p/catch (fn [error]
                          (is false (str error))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(deftest rtc-start-skips-when-remote-graph-is-not-ready-for-use-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state
               calls (atom [])]
           (reset! state/*db-worker :worker)
           (swap! state/state assoc
                  :rtc/uploading? false
                  :rtc/loading-graphs? false)
           (-> (p/with-redefs [state/get-rtc-graphs (fn [] [{:url "demo-graph"
                                                             :graph-ready-for-use? false}])
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! calls conj args)
                                                         (p/resolved :ok))]
                 (db-sync/<rtc-start! "demo-graph"))
               (p/then (fn [_]
                         (is (not-any? #(= :thread-api/db-sync-start (first %)) @calls))
                         (is (some #(= :thread-api/db-sync-stop (first %)) @calls))))
               (p/catch (fn [error]
                          (is false (str error))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(deftest rtc-start-syncs-auth-state-before-db-sync-start-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state
               calls (atom [])]
           (reset! state/*db-worker :worker)
           (reset! state/state (assoc state-prev
                                      :git/current-repo "demo-graph"
                                      :auth/id-token "id-token"
                                      :auth/access-token "access-token"
                                      :auth/refresh-token "refresh-token"
                                      :user/info {:sub "user-1"}
                                      :config {:a 1}
                                      :rtc/uploading? false
                                      :rtc/loading-graphs? false))
           (-> (p/with-redefs [user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               state/get-rtc-graphs (fn [] [{:url "demo-graph"
                                                             :graph-ready-for-use? true}])
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! calls conj args)
                                                         (p/resolved :ok))]
                 (db-sync/<rtc-start! "demo-graph"))
               (p/then (fn [_]
                         (is (= :thread-api/sync-app-state (ffirst @calls)))
                         (is (= (cond-> {:git/current-repo "demo-graph"
                                          :config {:a 1}
                                          :auth/id-token "id-token"
                                          :auth/access-token "access-token"
                                          :auth/refresh-token "refresh-token"
                                          :user/info {:sub "user-1"}}
                                   (seq config/OAUTH-DOMAIN)
                                   (assoc :auth/oauth-domain config/OAUTH-DOMAIN)

                                   (seq config/COGNITO-CLIENT-ID)
                                   (assoc :auth/oauth-client-id config/COGNITO-CLIENT-ID))
                                (second (first @calls))))
                         (is (= [:thread-api/db-sync-start "demo-graph"]
                                (second @calls)))))
               (p/catch (fn [error]
                          (is false (str error))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(deftest rtc-download-graph-emits-feedback-before-snapshot-fetch-test
  (let [trace (atom [])
        log-events (atom [])]
    (with-redefs [db-sync/http-base (fn [] "http://base")
                  state/set-state! (fn [k v]
                                     (swap! trace conj [:set k v]))
                  state/pub-event! (fn [[event payload :as e]]
                                     (when (and (= :rtc/log event)
                                                (= "graph-1" (:graph-uuid payload)))
                                       (swap! trace conj :log)
                                       (swap! log-events conj e)))
                  ;; Keep auth pending so we only validate immediate click-time feedback.
                  user-handler/task--ensure-id&access-token (fn [_resolve _reject] nil)
                  db-sync/fetch-json (fn [url _opts _schema]
                                       (swap! trace conj [:fetch url])
                                       (p/resolved {:t 1}))]
      (db-sync/<rtc-download-graph! "demo-graph" "graph-1")
      (is (= [[:set :rtc/downloading-graph-uuid "graph-1"] :log]
             (take 2 @trace)))
      (let [[event {:keys [type sub-type graph-uuid message]}] (first @log-events)]
        (is (= :rtc/log event))
        (is (= :rtc.log/download type))
        (is (= :download-progress sub-type))
        (is (= "graph-1" graph-uuid))
        (is (and (string? message)
                 (string/includes? message "Preparing")))))))

(deftest get-remote-graphs-includes-ready-for-use-flag-test
  (async done
         (let [graphs-state (atom nil)
               worker-prev @state/*db-worker
               ensure-calls (atom [])]
           (reset! state/*db-worker :worker)
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               db-sync/fetch-json (fn [_url _opts _schema]
                                                    (p/resolved {:graphs [{:graph-id "graph-1"
                                                                           :graph-name "demo"
                                                                           :schema-version "65"
                                                                           :graph-e2ee? true
                                                                           :graph-ready-for-use? false
                                                                           :created-at 1
                                                                           :updated-at 2}]
                                                                 :user-rsa-keys-exists? true}))
                               state/<invoke-db-worker (fn [& args]
                                                         (when (= :thread-api/db-sync-ensure-user-rsa-keys
                                                                  (first args))
                                                           (swap! ensure-calls conj args))
                                                         (p/resolved :ok))
                               state/set-state! (fn [k v]
                                                  (when (= k :rtc/graphs)
                                                    (reset! graphs-state v))
                                                  nil)
                               repo-handler/refresh-repos! (fn [] nil)]
                 (db-sync/<get-remote-graphs))
               (p/then (fn [graphs]
                         (is (= false (:graph-ready-for-use? (first graphs))))
                         (is (= false (:graph-ready-for-use? (first @graphs-state))))
                         (is (empty? @ensure-calls))))
               (p/catch (fn [error]
                          (is false (str error))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (done)))))))

(deftest get-remote-graphs-ensures-user-rsa-keys-when-server-missing-test
  (async done
         (let [worker-prev @state/*db-worker
               ensure-calls (atom [])]
           (reset! state/*db-worker :worker)
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               db-sync/fetch-json (fn [_url _opts _schema]
                                                    (p/resolved {:graphs []
                                                                 :user-rsa-keys-exists? false}))
                               state/<invoke-db-worker (fn [& args]
                                                         (when (= :thread-api/db-sync-ensure-user-rsa-keys
                                                                  (first args))
                                                           (swap! ensure-calls conj args))
                                                         (p/resolved {:public-key "pk"}))
                               state/set-state! (fn [& _] nil)
                               repo-handler/refresh-repos! (fn [] nil)]
                 (db-sync/<get-remote-graphs))
               (p/then (fn [_]
                         (is (= [[:thread-api/db-sync-ensure-user-rsa-keys
                                  {:ensure-server? true
                                   :server-rsa-keys-exists? false}]]
                                @ensure-calls))))
               (p/catch (fn [error]
                          (is false (str error))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (done)))))))

(deftest get-remote-graphs-syncs-auth-before-ensuring-user-rsa-keys-test
  (async done
         (let [worker-prev @state/*db-worker
               state-prev @state/state
               worker-calls (atom [])]
           (reset! state/*db-worker :worker)
           (swap! state/state assoc
                  :auth/id-token "id-token-1"
                  :auth/access-token "access-token-1"
                  :auth/refresh-token "refresh-token-1"
                  :auth/oauth-token-url "http://oauth/token"
                  :auth/oauth-client-id "client-1")
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               db-sync/fetch-json (fn [_url _opts _schema]
                                                    (p/resolved {:graphs []
                                                                 :user-rsa-keys-exists? false}))
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! worker-calls conj args)
                                                         (p/resolved {:public-key "pk"}))
                               state/set-state! (fn [& _] nil)
                               repo-handler/refresh-repos! (fn [] nil)]
                 (db-sync/<get-remote-graphs))
               (p/then (fn [_]
                         (is (= [:thread-api/sync-app-state
                                  :thread-api/db-sync-ensure-user-rsa-keys]
                                (mapv first @worker-calls)))
                         (is (= "refresh-token-1"
                                (:auth/refresh-token (second (first @worker-calls)))))))
               (p/catch (fn [error]
                          (is false (str error))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (reset! state/state state-prev)
                            (done)))))))

(deftest rtc-download-graph-sets-and-clears-downloading-state-test
  (async done
         (let [state-calls (atom [])
               worker-prev @state/*db-worker]
           (reset! state/*db-worker nil)
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               state/<invoke-db-worker (fn [& _] (p/resolved :ok))
                               state/pub-event! (fn [& _] nil)
                               state/set-state! (fn [k v]
                                                  (swap! state-calls conj [k v])
                                                  nil)]
                 (db-sync/<rtc-download-graph! "demo-graph" "graph-1" false))
               (p/then (fn [_]
                         (is (= [[:rtc/downloading-graph-uuid "graph-1"]
                                 [:rtc/downloading-graph-uuid nil]]
                                @state-calls))))
               (p/catch (fn [error]
                          (reset! state/*db-worker worker-prev)
                          (is false (str error))))
               (p/finally (fn []
                            (reset! state/*db-worker worker-prev)
                            (done)))))))

(deftest rtc-download-graph-rebinds-desktop-runtime-before-download-test
  (async done
         (let [runtime-bound-repo (atom "logseq_db_d")
               invoke-calls (atom [])]
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               util/electron? (fn [] true)
                               persist-db/<fetch-init-data (fn [repo _opts]
                                                             (reset! runtime-bound-repo repo)
                                                             (p/resolved {:schema {}
                                                                          :initial-data []}))
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! invoke-calls conj args)
                                                         (let [[op repo] args]
                                                           (case op
                                                             :thread-api/sync-app-state
                                                             (p/resolved :ok)

                                                             :thread-api/db-sync-download-graph-by-id
                                                             (if (= repo @runtime-bound-repo)
                                                               (p/resolved :ok)
                                                               (p/rejected
                                                                (ex-info "repo does not match bound repo"
                                                                         {:status 409
                                                                          :code :repo-mismatch
                                                                          :error {:code "repo-mismatch"
                                                                                  :message "repo does not match bound repo"
                                                                                  :repo repo
                                                                                  :bound-repo @runtime-bound-repo}})))

                                                             (p/resolved :ok))))
                               state/pub-event! (fn [& _] nil)
                               state/set-state! (fn [& _] nil)]
                 (db-sync/<rtc-download-graph! "db1" "graph-1" false))
               (p/then (fn [_]
                         (is (= "logseq_db_db1" @runtime-bound-repo))
                         (is (= :thread-api/sync-app-state
                                (ffirst @invoke-calls)))
                         (is (= :thread-api/db-sync-download-graph-by-id
                                (first (second @invoke-calls))))
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest rtc-download-graph-downloads-missing-assets-on-electron-test
  (async done
         (let [worker-calls (atom [])]
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               util/electron? (fn [] true)
                               persist-db/<fetch-init-data (fn [_repo _opts]
                                                             (p/resolved {:schema {}
                                                                          :initial-data []}))
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! worker-calls conj args)
                                                         (p/resolved :ok))
                               state/pub-event! (fn [& _] nil)
                               state/set-state! (fn [& _] nil)]
                 (db-sync/<rtc-download-graph! "db1" "graph-1" false))
               (p/then (fn [_]
                         (is (= [:thread-api/sync-app-state
                                 :thread-api/db-sync-download-graph-by-id
                                 :thread-api/db-sync-download-missing-assets]
                                (mapv first @worker-calls)))
                         (is (= ["logseq_db_db1" "graph-1"]
                                (rest (nth @worker-calls 2))))
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest rtc-download-graph-skips-runtime-rebind-outside-electron-test
  (async done
         (let [runtime-rebind-calls (atom [])
               worker-calls (atom [])]
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               util/electron? (fn [] false)
                               persist-db/<fetch-init-data (fn [& args]
                                                             (swap! runtime-rebind-calls conj args)
                                                             (p/resolved {:schema {}
                                                                          :initial-data []}))
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! worker-calls conj args)
                                                         (p/resolved :ok))
                               state/pub-event! (fn [& _] nil)
                               state/set-state! (fn [& _] nil)]
                 (db-sync/<rtc-download-graph! "db1" "graph-1" true))
               (p/then (fn [_]
                         (is (empty? @runtime-rebind-calls))
                         (is (= :thread-api/db-sync-download-graph-by-id
                                (ffirst @worker-calls)))
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest rtc-download-graph-syncs-auth-state-after-runtime-rebind-test
  (async done
         (let [worker-calls (atom [])]
           (-> (p/with-redefs [db-sync/http-base (fn [] "http://base")
                               user-handler/task--ensure-id&access-token (fn [resolve _reject]
                                                                           (resolve true))
                               util/electron? (fn [] true)
                               persist-db/<fetch-init-data (fn [_repo _opts]
                                                             (p/resolved {:schema {}
                                                                          :initial-data []}))
                               state/<invoke-db-worker (fn [& args]
                                                         (swap! worker-calls conj args)
                                                         (p/resolved :ok))
                               state/pub-event! (fn [& _] nil)
                               state/set-state! (fn [& _] nil)]
                 (db-sync/<rtc-download-graph! "db1" "graph-1" true))
               (p/then (fn [_]
                         (is (= :thread-api/sync-app-state
                                (ffirst @worker-calls)))
                         (is (= :thread-api/db-sync-download-graph-by-id
                                (first (second @worker-calls))))
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))
