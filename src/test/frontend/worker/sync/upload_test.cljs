(ns frontend.worker.sync.upload-test
  (:require [cljs.test :refer [async deftest is]]
            [datascript.core :as d]
            [frontend.worker-common.util :as worker-util]
            [frontend.worker.state :as worker-state]
            [frontend.worker.sync.apply-txs :as sync-apply]
            [frontend.worker.sync.client-op :as client-op]
            [frontend.worker.sync.crypt :as sync-crypt]
            [frontend.worker.sync.temp-sqlite :as sync-temp-sqlite]
            [frontend.worker.sync.util :as sync-util]
            [frontend.worker.sync.upload :as sync-upload]
            [logseq.common.util :as common-util]
            [logseq.db-sync.checksum :as sync-checksum]
            [promesa.core :as p]
            [clojure.string :as string]))

(deftest split-snapshot-rows-by-max-bytes-splits-rows-into-byte-capped-batches-test
  (let [sizes {:a 4
               :b 4
               :c 4
               :d 4}
        rows [[:a] [:b] [:c] [:d]]]
    (with-redefs [sync-upload/snapshot-rows-byte-length
                  (fn [rows']
                    (reduce + (map (fn [[addr]] (get sizes addr 0)) rows')))]
      (is (= [[[:a] [:b]]
              [[:c] [:d]]]
             (#'sync-upload/split-snapshot-rows-by-max-bytes rows 8))))))

(deftest split-snapshot-rows-by-max-bytes-fails-fast-for-oversized-single-row-test
  (let [sizes {:ok 3
               :too-big 11}
        rows [[:ok] [:too-big]]]
    (with-redefs [sync-upload/snapshot-rows-byte-length
                  (fn [rows']
                    (reduce + (map (fn [[addr]] (get sizes addr 0)) rows')))]
      (try
        (#'sync-upload/split-snapshot-rows-by-max-bytes rows 10)
        (is false "expected snapshot row too large error")
        (catch :default error
          (let [data (ex-data error)]
            (is (= "snapshot-row-too-large" (ex-message error)))
            (is (= 10 (:max-bytes data)))
            (is (= 11 (:row-size data)))
            (is (= :too-big (:addr data)))))))))

(deftest upload-snapshot-rows-batches-sets-reset-and-finished-flags-correctly-test
  (async done
         (let [calls* (atom [])
               rows-batches [[[1 "a" nil]]
                            [[2 "b" nil]]
                            [[3 "c" nil]]]]
           (-> (p/with-redefs [sync-upload/<snapshot-upload-body
                               (fn [rows]
                                 (p/resolved {:body rows
                                              :encoding nil}))]
                 (#'sync-upload/<upload-snapshot-rows-batches!
                  rows-batches
                  {:base "https://sync.example.test"
                   :graph-id "graph-1"
                   :first-batch? true
                   :finished? true
                   :checksum "abc+123="
                   :auth-fetch-f
                   (fn [url headers body]
                     (swap! calls* conj {:url url
                                         :headers headers
                                         :body body})
                     (p/resolved true))}))
               (p/then
                (fn [_]
                  (is (= 3 (count @calls*)))
                  (is (string/includes? (:url (nth @calls* 0)) "reset=true"))
                  (is (string/includes? (:url (nth @calls* 0)) "finished=false"))
                  (is (string/includes? (:url (nth @calls* 1)) "reset=false"))
                  (is (string/includes? (:url (nth @calls* 1)) "finished=false"))
                  (is (string/includes? (:url (nth @calls* 2)) "reset=false"))
                  (is (string/includes? (:url (nth @calls* 2)) "finished=true"))
                  (is (string/includes? (:url (nth @calls* 2)) "checksum=abc%2B123%3D"))
                  (done)))
               (p/catch
                (fn [error]
                  (is false (str error))
                  (done)))))))

(deftest drop-oversized-upload-datoms-drops-large-tldraw-page-values-test
  (let [datoms [{:e 1 :a :block/title :v "safe"}
                {:e 2 :a :logseq.property.tldraw/page :v {:id "small"}}
                {:e 3 :a :logseq.property.tldraw/page :v {:id "huge"}}]]
    (with-redefs [sync-upload/datom-value-byte-length
                  (fn [value]
                    (case (:id value)
                      "small" 32
                      "huge" 1500000
                      0))]
      (let [{:keys [kept dropped]} (#'sync-upload/drop-oversized-upload-datoms datoms)]
        (is (= 2 (count kept)))
        (is (= [1 2] (mapv :e kept)))
        (is (= 1 (count dropped)))
        (is (= {:a :logseq.property.tldraw/page
                :e 3
                :bytes 1500000}
               (first dropped)))))))

(deftest create-remote-graph-creates-new-remote-graph-when-no-remote-match-test
  (async done
         (let [calls* (atom [])]
           (-> (p/with-redefs [sync-crypt/<preflight-upload-e2ee! (fn [_repo graph-e2ee?]
                                                                    (swap! calls* conj [:preflight graph-e2ee?])
                                                                    (p/resolved nil))
                               sync-upload/list-remote-graphs! (fn []
                                                                  (swap! calls* conj [:list-remote-graphs])
                                                                  (p/resolved []))
                               sync-upload/<create-remote-graph-aux! (fn [repo opts]
                                                                       (swap! calls* conj [:create-aux repo opts])
                                                                       (p/resolved {:graph-id "new-graph-id"
                                                                                    :graph-e2ee? (:graph-e2ee? opts)}))]
                 (sync-upload/create-remote-graph! "repo-1" {:graph-e2ee? true
                                                              :graph-ready-for-use? false}))
               (p/then (fn [identity]
                         (is (= {:graph-id "new-graph-id" :graph-e2ee? true}
                                identity))
                         (is (= [[:list-remote-graphs]
                                 [:preflight true]
                                 [:create-aux "repo-1" {:graph-e2ee? true
                                                        :graph-ready-for-use? false}]]
                                @calls*))))
               (p/catch (fn [error]
                          (is false (str "unexpected error: " error))))
               (p/finally done)))))

(deftest create-remote-graph-aux-skips-rsa-keys-for-non-e2ee-graph-test
  (async done
         (let [calls* (atom [])]
           (-> (p/with-redefs [sync-crypt/<preflight-upload-e2ee! (fn [_repo graph-e2ee?]
                                                                    (swap! calls* conj [:preflight graph-e2ee?])
                                                                    (p/resolved nil))
                               sync-upload/list-remote-graphs! (fn []
                                                                  (swap! calls* conj [:list-remote-graphs])
                                                                  (p/resolved []))
                               sync-upload/http-base-url (fn [] "https://sync.example.test")
                               sync-util/require-auth-token! (fn [context]
                                                               (swap! calls* conj [:require-auth context]))
                               sync-crypt/ensure-user-rsa-keys! (fn [opts]
                                                                  (swap! calls* conj [:ensure-rsa opts])
                                                                  (p/resolved nil))
                               sync-util/fetch-json (fn [url request _opts]
                                                      (swap! calls* conj [:fetch url request])
                                                      (p/resolved {:graph-id "new-graph-id"
                                                                   :graph-e2ee? false}))
                               sync-upload/persist-upload-graph-identity! (fn [repo graph-id graph-e2ee?]
                                                                            (swap! calls* conj [:persist repo graph-id graph-e2ee?])
                                                                            {:graph-id graph-id
                                                                             :graph-e2ee? graph-e2ee?})]
                 (sync-upload/create-remote-graph! "repo-1" {:graph-e2ee? false
                                                              :graph-ready-for-use? false}))
               (p/then (fn [identity]
                         (is (= {:graph-id "new-graph-id"
                                 :graph-name "repo-1"
                                 :schema-version nil
                                 :graph-e2ee? false
                                 :graph-ready-for-use? false}
                                identity))
                         (is (not-any? #(= :ensure-rsa (first %)) @calls*))
                         (is (= [[:list-remote-graphs]
                                 [:preflight false]
                                 [:require-auth {:repo "repo-1" :field :auth-token}]
                                 [:fetch "https://sync.example.test/graphs"
                                  {:method "POST"
                                   :headers {"content-type" "application/json"}
                                   :body "{\"graph-name\":\"repo-1\",\"schema-version\":null,\"graph-e2ee?\":false,\"graph-ready-for-use?\":false}"}]
                                 [:persist "repo-1" "new-graph-id" false]]
                                @calls*))))
               (p/catch (fn [error]
                          (is false (str "unexpected error: " error))))
               (p/finally done)))))

(deftest create-remote-graph-aux-returns-ready-for-use-flag-from-response-test
  (async done
         (-> (p/with-redefs [sync-upload/http-base-url (fn [] "https://sync.example.test")
                             sync-util/require-auth-token! (fn [_context] nil)
                             sync-util/fetch-json (fn [_url _request _opts]
                                                    (p/resolved {:graph-id "new-graph-id"
                                                                 :graph-e2ee? false
                                                                 :graph-ready-for-use? false}))
                             sync-upload/persist-upload-graph-identity! (fn [_repo graph-id graph-e2ee?]
                                                                          {:graph-id graph-id
                                                                           :graph-e2ee? graph-e2ee?})]
               (#'sync-upload/<create-remote-graph-aux! "repo-1" {:graph-e2ee? false
                                                                   :graph-ready-for-use? true}))
             (p/then (fn [created]
                       (is (= {:graph-id "new-graph-id"
                               :graph-name "repo-1"
                               :schema-version nil
                               :graph-e2ee? false
                               :graph-ready-for-use? false}
                              created))))
             (p/catch (fn [error]
                        (is false (str "unexpected error: " error))))
             (p/finally done))))

(defn- <upload-graph-with-kvs-rows!
  "Runs `upload-graph!` for repo-1 with stubbed graph create and snapshot I/O.
  The snapshot has `kvs-rows`. Resolves to the upload result and the snapshot
  upload URLs."
  [kvs-rows]
  (let [upload-urls (atom [])]
    (p/with-redefs [sync-upload/http-base-url (fn [] "https://sync.example.test")
                    worker-state/get-datascript-conn (fn [_repo] (d/create-conn))
                    worker-util/post-message (fn [& _] nil)
                    sync-crypt/graph-e2ee? (fn [_repo] false)
                    sync-upload/create-remote-graph! (fn [_repo _opts]
                                                       (p/resolved {:graph-id "graph-1"
                                                                    :graph-name "repo-1"
                                                                    :schema-version "65"
                                                                    :graph-e2ee? false
                                                                    :graph-ready-for-use? false}))
                    sync-checksum/recompute-checksum (fn [_db] "checksum-1")
                    client-op/update-local-checksum (fn [& _] nil)
                    sync-upload/<prepare-upload-temp-sqlite! (fn [& _] (p/resolved {:db :temp-db}))
                    sync-upload/count-kvs-rows (fn [_db] (count kvs-rows))
                    sync-upload/fetch-kvs-rows (fn [_db last-addr _limit]
                                                 (clj->js (filterv #(> (first %) last-addr) kvs-rows)))
                    sync-upload/<snapshot-upload-body (fn [rows]
                                                        (p/resolved {:body rows :encoding nil}))
                    sync-util/fetch-json (fn [url _request _opts]
                                           (swap! upload-urls conj url)
                                           (p/resolved {:ok true :count 1}))
                    sync-apply/clear-pending-txs! (fn [_repo] nil)
                    client-op/reset-local-tx (fn [_repo] nil)
                    client-op/add-all-exists-asset-as-ops (fn [_repo] nil)
                    sync-temp-sqlite/cleanup-temp-sqlite! (fn [_temp] nil)]
      (p/let [result (sync-upload/upload-graph! "repo-1")]
        {:result result
         :upload-urls @upload-urls}))))

(deftest upload-graph-returns-uploaded-graph-ready-for-use-test
  (async done
         (-> (<upload-graph-with-kvs-rows! [[1 "a" nil] [2 "b" nil]])
             (p/then (fn [{:keys [result upload-urls]}]
                       (is (string/includes? (last upload-urls) "finished=true")
                           "the last snapshot batch is sent as finished")
                       (is (= {:graph-id "graph-1"
                               :graph-name "repo-1"
                               :schema-version "65"
                               :graph-e2ee? false
                               :graph-ready-for-use? true}
                              result)
                           "the created graph, now ready for use")))
             (p/catch (fn [error]
                        (is false (str "unexpected error: " error))))
             (p/finally done))))

(deftest upload-graph-without-snapshot-rows-is-not-ready-for-use-test
  (async done
         (-> (<upload-graph-with-kvs-rows! [])
             (p/then (fn [{:keys [result upload-urls]}]
                       (is (empty? upload-urls) "no batch is sent as finished")
                       (is (false? (:graph-ready-for-use? result)))))
             (p/catch (fn [error]
                        (is false (str "unexpected error: " error))))
             (p/finally done))))

(defn- <upload-e2ee-graph!
  "Runs `upload-graph!` for the e2ee repo-1 with `upload-opts`, stubbed graph create
  (at 5000 ms on the clock) and snapshot I/O, and `<ensure-graph-aes-key` answering
  with `<aes-key`. Resolves to the result or error, the `<ensure-graph-aes-key`
  calls and the snapshot upload URLs."
  [upload-opts <aes-key]
  (let [*now (atom 1000)
        aes-key-calls (atom [])
        upload-urls (atom [])]
    (p/with-redefs [sync-upload/http-base-url (fn [] "https://sync.example.test")
                    worker-state/get-datascript-conn (fn [_repo] (d/create-conn))
                    worker-util/post-message (fn [& _] nil)
                    common-util/time-ms (fn [] @*now)
                    sync-crypt/graph-e2ee? (fn [_repo] true)
                    sync-upload/create-remote-graph! (fn [_repo _opts]
                                                       (reset! *now 5000)
                                                       (p/resolved {:graph-id "graph-1"
                                                                    :graph-name "repo-1"
                                                                    :schema-version "65"
                                                                    :graph-e2ee? true
                                                                    :graph-ready-for-use? false}))
                    sync-crypt/<ensure-graph-aes-key (fn [& args]
                                                       (swap! aes-key-calls conj (vec args))
                                                       (<aes-key))
                    sync-checksum/recompute-checksum (fn [_db] "checksum-1")
                    client-op/update-local-checksum (fn [& _] nil)
                    sync-upload/<prepare-upload-temp-sqlite! (fn [& _] (p/resolved {:db :temp-db}))
                    sync-upload/count-kvs-rows (fn [_db] 1)
                    sync-upload/fetch-kvs-rows (fn [_db last-addr _limit]
                                                 (clj->js (filterv #(> (first %) last-addr) [[1 "a" nil]])))
                    sync-upload/<snapshot-upload-body (fn [rows]
                                                        (p/resolved {:body rows :encoding nil}))
                    sync-util/fetch-json (fn [url _request _opts]
                                           (swap! upload-urls conj url)
                                           (p/resolved {:ok true :count 1}))
                    sync-apply/clear-pending-txs! (fn [_repo] nil)
                    client-op/reset-local-tx (fn [_repo] nil)
                    client-op/add-all-exists-asset-as-ops (fn [_repo] nil)
                    sync-temp-sqlite/cleanup-temp-sqlite! (fn [_temp] nil)]
      (-> (if (some? upload-opts)
            (sync-upload/upload-graph! "repo-1" upload-opts)
            (sync-upload/upload-graph! "repo-1"))
          (p/then (fn [result] {:result result}))
          (p/catch (fn [error] {:error error}))
          (p/then (fn [outcome]
                    (assoc outcome
                           :aes-key-calls @aes-key-calls
                           :upload-urls @upload-urls)))))))

(deftest upload-graph-binds-the-created-graph-to-the-apps-pending-user-test
  (async done
         (-> (<upload-e2ee-graph! {:pending-remote-graph {:user-id "user-1" :window-ms 30000}}
                                  #(p/resolved :aes-key))
             (p/then (fn [{:keys [result error aes-key-calls upload-urls]}]
                       (is (nil? error) (str error))
                       (is (= [["repo-1" "graph-1" {:user-id "user-1"
                                                    :window-ms 30000
                                                    :graph-id "graph-1"
                                                    :added-at 5000}]]
                              aes-key-calls)
                           "the aes-key fetch knows the graph is pending from its create on")
                       (is (true? (:graph-ready-for-use? result)))
                       (is (= 1 (count upload-urls)))))
             (p/finally done))))

(deftest upload-graph-without-pending-user-has-no-pending-graph-test
  (async done
         ;; e.g. the CLI's upload
         (-> (<upload-e2ee-graph! nil #(p/resolved :aes-key))
             (p/then (fn [{:keys [error aes-key-calls]}]
                       (is (nil? error) (str error))
                       (is (= [["repo-1" "graph-1" nil]] aes-key-calls))))
             (p/finally done))))

(deftest upload-graph-stops-when-the-pending-graph-aes-key-retry-gives-up-test
  (async done
         (-> (<upload-e2ee-graph! {:pending-remote-graph {:user-id "user-1" :window-ms 30000}}
                                  #(p/rejected (ex-info "graph aes-key still forbidden after create"
                                                        {:code :db-sync/pending-graph-aes-key-forbidden
                                                         :graph-id "graph-1"})))
             (p/then (fn [{:keys [result error upload-urls]}]
                       (is (nil? result))
                       (is (= :db-sync/pending-graph-aes-key-forbidden (:code (ex-data error)))
                           "the app gets the give-up error")
                       (is (empty? upload-urls) "no snapshot is sent")))
             (p/finally done))))

(deftest create-remote-graph-rejects-matching-remote-graph-test
  (async done
         (let [create-aux-called? (atom false)]
           (-> (p/with-redefs [sync-crypt/<preflight-upload-e2ee! (fn [_repo _graph-e2ee?]
                                                                    (p/resolved nil))
                               sync-upload/list-remote-graphs! (fn []
                                                                  (p/resolved [{:graph-name "repo-1"}]))
                               sync-upload/<create-remote-graph-aux! (fn [_repo _opts]
                                                                       (reset! create-aux-called? true)
                                                                       (p/resolved {:graph-id "new-graph-id"}))]
                 (sync-upload/create-remote-graph! "repo-1" {:graph-e2ee? true
                                                              :graph-ready-for-use? false}))
               (p/then (fn [_]
                         (is false "expected graph-already-exists error")))
               (p/catch (fn [error]
                          (is (= "remote graph already exists; delete it before uploading again"
                                 (ex-message error)))
                          (is (= :db-sync/graph-already-exists (:code (ex-data error))))
                          (is (= "repo-1" (:graph-name (ex-data error))))
                          (is (false? @create-aux-called?))))
               (p/finally done)))))

(deftest create-remote-graph-missing-e2ee-password-does-not-create-remote-graph-test
  (async done
         (let [calls* (atom [])]
           (-> (p/with-redefs [sync-upload/list-remote-graphs! (fn []
                                                                  (swap! calls* conj :list-remote-graphs)
                                                                  (p/resolved []))
                               sync-crypt/<preflight-upload-e2ee! (fn [_repo _graph-e2ee?]
                                                                    (swap! calls* conj :preflight)
                                                                    (p/rejected (ex-info "missing-e2ee-password"
                                                                                         {:code :db-sync/missing-e2ee-password
                                                                                          :field :e2ee-password
                                                                                          :reason :missing-persisted-password
                                                                                          :hint "Provide --e2ee-password to persist it."})))
                               sync-upload/<create-remote-graph-aux! (fn [_repo _opts]
                                                                       (swap! calls* conj :create-remote-graph)
                                                                       (p/resolved {:graph-id "new-graph-id"}))]
                 (sync-upload/create-remote-graph! "repo-1" {:graph-e2ee? true
                                                              :graph-ready-for-use? false}))
               (p/then (fn [_]
                         (is false "expected missing e2ee password error")))
               (p/catch (fn [error]
                          (is (= "missing-e2ee-password" (ex-message error)))
                          (is (= :db-sync/missing-e2ee-password (:code (ex-data error))))
                          (is (= [:list-remote-graphs :preflight] @calls*))))
               (p/finally done)))))

(deftest create-remote-graph-missing-e2ee-password-does-not-run-create-aux-test
  (async done
         (let [create-aux-called? (atom false)]
           (-> (p/with-redefs [sync-upload/list-remote-graphs! (fn [] (p/resolved []))
                               sync-crypt/<preflight-upload-e2ee! (fn [_repo _graph-e2ee?]
                                                                    (p/rejected (ex-info "missing-e2ee-password"
                                                                                         {:code :db-sync/missing-e2ee-password})))
                               sync-upload/<create-remote-graph-aux! (fn [_repo _opts]
                                                                       (reset! create-aux-called? true)
                                                                       (p/resolved {:graph-id "new-graph-id"}))]
                 (sync-upload/create-remote-graph! "repo-1" {:graph-e2ee? true
                                                              :graph-ready-for-use? false}))
               (p/then (fn [_]
                         (is false "expected missing e2ee password error")))
               (p/catch (fn [_error]
                          (is (false? @create-aux-called?))))
               (p/finally done)))))
