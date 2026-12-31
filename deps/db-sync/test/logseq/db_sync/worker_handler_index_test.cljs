(ns logseq.db-sync.worker-handler-index-test
  (:require [cljs.test :refer [async deftest is]]
            [clojure.string :as string]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.index :as index]
            [logseq.db-sync.node.storage :as node-storage]
            [logseq.db-sync.worker.auth :as auth]
            [logseq.db-sync.worker.handler.index :as index-handler]
            [promesa.core :as p]))

(deftest graph-access-response-with-timing-caches-result-test
  (async done
         (let [request (js/Request. "http://localhost/sync/graph-1"
                                    #js {:headers #js {"authorization" "Bearer token-cache-hit"}})
               env #js {"DB" #js {}}
               auth-count (atom 0)
               query-count (atom 0)]
           (-> (p/with-redefs [auth/auth-claims (fn [_request _env]
                                                  (swap! auth-count inc)
                                                  (p/resolved #js {"sub" "user-1"}))
                               index/<user-has-access-to-graph? (fn [_db _graph-id _user-id]
                                                                  (swap! query-count inc)
                                                                  (p/resolved true))]
                 (p/let [first-result (index-handler/graph-access-response-with-timing request env "graph-1")
                         second-result (index-handler/graph-access-response-with-timing request env "graph-1")]
                   (is (= 200 (.-status (:response first-result))))
                   (is (= 200 (.-status (:response second-result))))
                   (is (= 1 @auth-count))
                   (is (= 1 @query-count))
                   (is (false? (get-in first-result [:timing :cache-hit?])))
                   (is (true? (get-in second-result [:timing :cache-hit?])))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest graph-access-response-with-timing-does-not-upsert-user-test
  (async done
         (let [request (js/Request. "http://localhost/sync/graph-2"
                                    #js {:headers #js {"authorization" "Bearer token-no-upsert"}})
               env #js {"DB" #js {}}]
           (-> (p/with-redefs [auth/auth-claims (fn [_request _env]
                                                  (p/resolved #js {"sub" "user-2"}))
                               index/<user-upsert! (fn [& _]
                                                     (throw (ex-info "should-not-upsert" {})))
                               index/<user-has-access-to-graph? (fn [_db _graph-id _user-id]
                                                                  (p/resolved true))]
                 (p/let [result (index-handler/graph-access-response-with-timing request env "graph-2")]
                   (is (= 200 (.-status (:response result))))
                   (is (= true (get-in result [:timing :access-ok?])))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest graphs-access-returns-gone-for-retired-graph-test
  (async done
         (let [request (js/Request. "http://localhost/graphs/graph-1/access" #js {:method "GET"})
               url (js/URL. (.-url request))]
           (-> (p/with-redefs [index/<user-has-access-to-graph? (fn [_db _graph-id _user-id]
                                                                  (p/resolved false))
                               index/<retired-reservation? (fn [_db graph-id]
                                                             (p/resolved (= "graph-1" graph-id)))]
                 (p/let [resp (index-handler/handle {:db :db
                                                     :env #js {}
                                                     :request request
                                                     :url url
                                                     :claims #js {"sub" "user-1"}
                                                     :route {:handler :graphs/access
                                                             :path-params {:graph-id "graph-1"}}})]
                   (is (= 410 (.-status resp)))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest graphs-create-defaults-ready-for-use-true-test
  (async done
         (let [request (js/Request. "http://localhost/graphs" #js {:method "POST"})
               url (js/URL. (.-url request))
               d1-runs (atom [])]
           (-> (p/with-redefs [common/read-json (fn [_]
                                                  (p/resolved #js {"graph-name" "Graph 1"
                                                                   "schema-version" "65"}))
                               index/<user-rsa-key-pair (fn [_db _user-id]
                                                          (p/resolved {:public-key "pk"
                                                                       :encrypted-private-key "enc"}))
                               index/<create-graph! (fn [& args]
                                                      (swap! d1-runs conj args)
                                                      (p/resolved {:graph-id "created" :graph-e2ee? true
                                                                   :graph-ready-for-use? true}))]
                 (p/let [resp (index-handler/handle {:db :db
                                                     :env #js {}
                                                     :request request
                                                     :url url
                                                     :claims #js {"sub" "user-1"}
                                                     :route {:handler :graphs/create
                                                             :path-params {}}})
                         text (.text resp)
                         body (js->clj (js/JSON.parse text) :keywordize-keys true)
                         graph-insert (first @d1-runs)]
                   (is (= 200 (.-status resp)))
                   (is (true? (last graph-insert)))
                   (is (= true (:graph-ready-for-use? body)))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest graphs-list-includes-user-rsa-keys-exists-flag-true-test
  (async done
         (let [request (js/Request. "http://localhost/graphs" #js {:method "GET"})
               url (js/URL. (.-url request))]
           (-> (p/with-redefs [index/<index-list (fn [_db _user-id]
                                                   (p/resolved []))
                               index/<user-rsa-key-pair (fn [_db _user-id]
                                                          (p/resolved {:public-key "pk"
                                                                       :encrypted-private-key "enc"}))]
                 (p/let [resp (index-handler/handle {:db :db
                                                     :env #js {}
                                                     :request request
                                                     :url url
                                                     :claims #js {"sub" "user-1"}
                                                     :route {:handler :graphs/list
                                                             :path-params {}}})
                         text (.text resp)
                         body (js->clj (js/JSON.parse text) :keywordize-keys true)]
                   (is (= 200 (.-status resp)))
                   (is (= [] (:graphs body)))
                   (is (= true (:user-rsa-keys-exists? body)))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest graphs-list-includes-user-rsa-keys-exists-flag-false-test
  (async done
         (let [request (js/Request. "http://localhost/graphs" #js {:method "GET"})
               url (js/URL. (.-url request))]
           (-> (p/with-redefs [index/<index-list (fn [_db _user-id]
                                                   (p/resolved []))
                               index/<user-rsa-key-pair (fn [_db _user-id]
                                                          (p/resolved nil))]
                 (p/let [resp (index-handler/handle {:db :db
                                                     :env #js {}
                                                     :request request
                                                     :url url
                                                     :claims #js {"sub" "user-1"}
                                                     :route {:handler :graphs/list
                                                             :path-params {}}})
                         text (.text resp)
                         body (js->clj (js/JSON.parse text) :keywordize-keys true)]
                   (is (= 200 (.-status resp)))
                   (is (= [] (:graphs body)))
                   (is (= false (:user-rsa-keys-exists? body)))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest graphs-create-e2ee-requires-user-rsa-key-pair-test
  (async done
         (let [request (js/Request. "http://localhost/graphs" #js {:method "POST"})
               url (js/URL. (.-url request))
               index-upsert-calls* (atom 0)]
           (-> (p/with-redefs [common/read-json (fn [_]
                                                  (p/resolved #js {"graph-name" "Graph E2EE"
                                                                   "schema-version" "65"
                                                                   "graph-e2ee?" true}))
                               index/<user-rsa-key-pair (fn [_db _user-id]
                                                          (p/resolved nil))
                               index/<create-graph! (fn [& _]
                                                      (swap! index-upsert-calls* inc)
                                                      (p/resolved {:graph-id "created" :graph-e2ee? false
                                                                   :graph-ready-for-use? true}))]
                 (p/let [resp (index-handler/handle {:db :db
                                                     :env #js {}
                                                     :request request
                                                     :url url
                                                     :claims #js {"sub" "user-1"}
                                                     :route {:handler :graphs/create
                                                             :path-params {}}})
                         text (.text resp)
                         body (js->clj (js/JSON.parse text) :keywordize-keys true)]
                   (is (= 400 (.-status resp)))
                   (is (= "missing user rsa key pair" (:error body)))
                   (is (zero? @index-upsert-calls*))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest graphs-create-non-e2ee-skips-user-rsa-key-pair-test
  (async done
         (let [request (js/Request. "http://localhost/graphs" #js {:method "POST"})
               url (js/URL. (.-url request))
               index-upsert-calls* (atom 0)]
           (-> (p/with-redefs [common/read-json (fn [_]
                                                  (p/resolved #js {"graph-name" "Graph Plain"
                                                                   "schema-version" "65"
                                                                   "graph-e2ee?" false}))
                               index/<user-rsa-key-pair (fn [_db _user-id]
                                                          (p/resolved nil))
                               index/<create-graph! (fn [& _]
                                                      (swap! index-upsert-calls* inc)
                                                      (p/resolved {:graph-id "created" :graph-e2ee? false
                                                                   :graph-ready-for-use? true}))]
                 (p/let [resp (index-handler/handle {:db :db
                                                     :env #js {}
                                                     :request request
                                                     :url url
                                                     :claims #js {"sub" "user-1"}
                                                     :route {:handler :graphs/create
                                                             :path-params {}}})
                         text (.text resp)
                         body (js->clj (js/JSON.parse text) :keywordize-keys true)]
                   (is (= 200 (.-status resp)))
                   (is (string? (:graph-id body)))
                   (is (= false (:graph-e2ee? body)))
                   (is (= 1 @index-upsert-calls*))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest graphs-create-with-and-without-reservations-test
  (async done
    (let [raw (new node-storage/sqlite ":memory:" nil)
          db (#'node-storage/wrap-db raw)
          reservation (apply str (repeat 16 "1a"))
          create (fn [graph-name ready? creation-id]
                   (let [body (cond-> {:graph-name graph-name :schema-version "65"
                                       :graph-e2ee? false :graph-ready-for-use? ready?}
                                creation-id (assoc :creation-id creation-id))
                         request (js/Request. "http://localhost/graphs"
                                              #js {:method "POST" :body (js/JSON.stringify (clj->js body))})]
                     (p/let [response (index-handler/handle {:db db :env #js {} :request request
                                                            :url (js/URL. (.-url request))
                                                            :claims #js {"sub" "test-user"}
                                                            :route {:handler :graphs/create}})
                             result (.json response)]
                       [(.-status response) (aget result "graph-id")])))]
      (-> (p/let [_ (index/<index-init! db)
                  empty-graph (create "Empty" true reservation)
                  retry (create "Empty" true reservation)
                  snapshot (create "Snapshot" false reservation)
                  snapshot-retry (create "Snapshot" false reservation)
                  invalid (create "Invalid" true "invalid")
                  conflict (create "Empty" true (apply str (repeat 32 "0")))
                  legacy (create "Legacy" true nil)
                  duplicate (create "Legacy" true nil)
                  another (create "Another" true nil)
                  _ (index/<graph-delete-metadata! db (second snapshot))
                  _ (index/<graph-delete-index-entry! db (second snapshot))
                  retired (create "Snapshot" false reservation)]
            (is (= 410 (first retired)))
            ;; These IDs must match the native client's reservations.
            (is (= [200 "0e18dfba-125c-8d38-a66c-0b33705950c3"] empty-graph retry))
            (is (= [200 "dc4981ed-79e8-8ff3-aa9f-2480bde4538f"] snapshot snapshot-retry))
            (is (= 400 (first invalid) (first conflict) (first duplicate)))
            (is (= 200 (first legacy) (first another)))
            (is (not= (second legacy) (second another))))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn [] (.close raw) (done)))))))

(deftest graphs-delete-requires-manager-and-uses-node-delete-hook-test
  (async done
         (let [request (js/Request. "http://localhost/graphs/graph-1" #js {:method "DELETE"})
               url (js/URL. (.-url request))
               hook-calls* (atom [])
               response (fn [user-id]
                          (index-handler/handle {:db :db
                                                 :env #js {"DB_SYNC_DELETE_GRAPH"
                                                           (fn [graph-id]
                                                             (swap! hook-calls* conj graph-id)
                                                             (p/resolved true))}
                                                 :request request
                                                 :url url
                                                 :claims #js {"sub" user-id}
                                                 :route {:handler :graphs/delete
                                                         :path-params {:graph-id "graph-1"}}}))]
           (-> (p/with-redefs [index/<user-has-access-to-graph? (fn [_db _graph-id _user-id]
                                                                  (p/resolved true))
                               index/<user-is-manager? (fn [_db _graph-id user-id]
                                                         (p/resolved (= "manager" user-id)))
                               index/<graph-delete-metadata! (fn [_db _graph-id]
                                                               (p/resolved true))
                               index/<graph-delete-index-entry! (fn [_db _graph-id]
                                                                  (p/resolved true))]
                 (p/let [denied (response "member")
                         _ (is (= 403 (.-status denied)))
                         _ (is (empty? @hook-calls*))
                         resp (response "manager")
                         text (.text resp)
                         body (js->clj (js/JSON.parse text) :keywordize-keys true)]
                   (is (= 200 (.-status resp)))
                   (is (= {:graph-id "graph-1" :deleted true} body))
                   (is (= ["graph-1"] @hook-calls*))))
               (p/then (fn []
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))
