(ns frontend.worker.sync.crypt-test
  (:require [cljs.test :refer [deftest is async]]
            [clojure.string :as string]
            [frontend.common.crypt :as crypt]
            [frontend.worker-common.util :as worker-util]
            [frontend.worker.platform :as platform]
            [frontend.worker.state :as worker-state]
            [frontend.worker.sync.auth :as sync-auth]
            [frontend.worker.sync.crypt :as sync-crypt]
            [frontend.worker.sync.util :as sync-util]
            [frontend.worker.ui-request :as ui-request]
            [logseq.db :as ldb]
            [logseq.db-sync.worker.handler.e2ee :as e2ee-handler]
            [promesa.core :as p]))

(def ^:private decrypt-snapshot-datoms-batch-orig sync-crypt/<decrypt-snapshot-datoms-batch)

(defn- <encrypt-text-for-snapshot
  [aes-key value]
  (p/let [encrypted (crypt/<encrypt-text aes-key (ldb/write-transit-str value))]
    (ldb/write-transit-str encrypted)))

(deftest password-change-succeeds-when-local-cache-write-fails-test
  (async done
    (let [cloud-key-pair (atom {:public-key "public-key"
                               :encrypted-private-key "old-encrypted-key"})
          writes (atom [])
          <reject-write (fn [k _]
                          (swap! writes conj k)
                          (p/rejected (js/Error. "Local KV write failed")))
          stale (ldb/write-transit-str (assoc @cloud-key-pair :encrypted-private-key "stale"))
          node-platform {:env {:runtime :node :owner-source :cli}
                         :storage {:read-text! (constantly (p/resolved "{\"refresh-token\":\"test-token\"}"))}
                         :kv {:get (constantly (p/resolved stale)) :set! <reject-write}
                         :crypto {:save-secret-text! <reject-write}}]
      (-> (p/with-redefs [sync-crypt/e2ee-base (constantly "https://sync.example.test")
                          sync-crypt/<resolve-user-uuid (constantly (p/resolved "user-1"))
                          sync-crypt/<re-encrypt-private-key (fn [encrypted-key _ _]
                                                               (is (= "old-encrypted-key" encrypted-key))
                                                               (p/resolved "new-encrypted-key"))
                          crypt/<encrypt-text-by-text-password (constantly {:cipher "password-cache"})
                          sync-util/fetch-json (fn [_ {:keys [method body]} _]
                                                 (when (= "POST" method)
                                                   (reset! cloud-key-pair
                                                           (js->clj (js/JSON.parse body) :keywordize-keys true)))
                                                 (p/resolved @cloud-key-pair))
                          platform/current (constantly node-platform)]
            (sync-crypt/<change-e2ee-password! nil "user-1" "old-password" "new-password"))
          (p/then (fn [result]
                    (is (nil? result))
                    (is (= ["rtc-user-rsa-key-pair###https://sync.example.test###user-1"
                            "logseq-encrypted-password"] @writes))
                    (is (= "new-encrypted-key" (:encrypted-private-key @cloud-key-pair)))))
          (p/catch (fn [error]
                     (is (= "new-encrypted-key" (:encrypted-private-key @cloud-key-pair)))
                     (is false (str "Password rotation failed after upload: " error))))
          (p/finally done)))))

(deftest cli-node-auth-token-reads-state-test
  (let [config-prev @worker-state/*db-sync-config
        state-prev @worker-state/*state]
    (reset! worker-state/*db-sync-config {:ws-url "wss://example.com/sync/%s"})
    (reset! worker-state/*state (assoc state-prev :auth/id-token "state-token"))
    (try
      (with-redefs [platform/current (fn [] {:env {:runtime :node
                                                   :owner-source :cli}})]
        (is (= "state-token" (sync-util/auth-token))))
      (finally
        (reset! worker-state/*db-sync-config config-prev)
        (reset! worker-state/*state state-prev)))))

(deftest cli-node-get-user-uuid-reads-state-token-test
  (let [config-prev @worker-state/*db-sync-config
        state-prev @worker-state/*state]
    (reset! worker-state/*db-sync-config {:ws-url "wss://example.com/sync/%s"})
    (reset! worker-state/*state (assoc state-prev :auth/id-token "state-token"))
    (try
      (with-redefs [platform/current (fn [] {:env {:runtime :node
                                                   :owner-source :cli}})
                    worker-util/parse-jwt (fn [token]
                                            (if (= token "state-token")
                                              {:sub "state-user-id"}
                                              {}))]
        (is (= "state-user-id" (#'sync-crypt/get-user-uuid))))
      (finally
        (reset! worker-state/*db-sync-config config-prev)
        (reset! worker-state/*state state-prev)))))

(deftest desktop-token-path-keeps-id-token-behavior-test
  (let [config-prev @worker-state/*db-sync-config
        state-prev @worker-state/*state]
    (reset! worker-state/*db-sync-config {:ws-url "wss://example.com/sync/%s"})
    (reset! worker-state/*state (assoc state-prev :auth/id-token "state-token"))
    (try
      (with-redefs [platform/current (fn [] {:env {:runtime :node
                                                   :owner-source :electron}})
                    worker-util/parse-jwt (fn [token]
                                            (if (= token "state-token")
                                              {:sub "state-user-id"}
                                              {}))]
        (is (= "state-token" (sync-util/auth-token)))
        (is (= "state-user-id" (#'sync-crypt/get-user-uuid))))
      (finally
        (reset! worker-state/*db-sync-config config-prev)
        (reset! worker-state/*state state-prev)))))

(deftest resolve-user-uuid-falls-back-to-resolved-token-test
  (async done
         (-> (p/with-redefs [sync-crypt/get-user-uuid (fn [] nil)
                             sync-auth/<resolve-ws-token (fn [] (p/resolved "fresh-token"))
                             worker-util/parse-jwt (fn [token]
                                                     (if (= token "fresh-token")
                                                       {:sub "fresh-user-id"}
                                                       {}))]
               (#'sync-crypt/<resolve-user-uuid))
             (p/then (fn [user-id]
                       (is (= "fresh-user-id" user-id))))
             (p/catch (fn [e]
                        (is false (str e))))
             (p/finally done))))

(deftest get-item-preserves-uint8array-type-test
  (async done
         (let [expected (js/Uint8Array. #js [9 8 7])]
           (-> (p/with-redefs [platform/current (fn [] {:runtime :test})
                               platform/kv-get (fn [_platform' _k]
                                                 (p/resolved expected))]
                 (#'sync-crypt/<get-item "rtc-encrypted-aes-key###graph-1"))
               (p/then (fn [result]
                         (is (instance? js/Uint8Array result))
                         (is (= [9 8 7] (vec (js->clj result))))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest graph-e2ee-preserves-nil-kv-value-test
  (with-redefs [worker-state/get-datascript-conn (fn [_repo]
                                                    (atom {}))
                ldb/get-graph-rtc-e2ee? (fn [_db]
                                          nil)]
    (is (nil? (sync-crypt/graph-e2ee? "logseq_db_demo")))))

(deftest graph-e2ee-preserves-false-kv-value-test
  (with-redefs [worker-state/get-datascript-conn (fn [_repo]
                                                    (atom {}))
                ldb/get-graph-rtc-e2ee? (fn [_db]
                                          false)]
    (is (= false (sync-crypt/graph-e2ee? "logseq_db_demo")))))

(deftest save-e2ee-password-uses-secret-storage-in-browser-runtime-test
  (async done
         (let [platform-map {:env {:runtime :browser}}
               state-prev @worker-state/*state
               secret-calls (atom [])
               file-calls (atom [])
               auth-read-calls (atom [])
               encrypt-calls (atom [])]
           (reset! worker-state/*state (assoc state-prev :auth/refresh-token "refresh-from-state"))
           (-> (p/with-redefs [crypt/<encrypt-text-by-text-password (fn [refresh-token password]
                                                                      (swap! encrypt-calls conj [refresh-token password])
                                                                      {:cipher "payload"})
                               platform/current (fn [] platform-map)
                               platform/read-text! (fn [platform' path]
                                                     (swap! auth-read-calls conj {:platform platform'
                                                                                  :path path})
                                                     (p/resolved "{\"refresh-token\":\"refresh-from-auth-file\"}"))
                               platform/save-secret-text! (fn [platform' key text]
                                                            (swap! secret-calls conj {:platform platform'
                                                                                      :key key
                                                                                      :text text})
                                                            (p/resolved nil))
                               platform/write-text! (fn [platform' path text]
                                                      (swap! file-calls conj {:platform platform'
                                                                              :path path
                                                                              :text text})
                                                      (p/resolved nil))]
                 (#'sync-crypt/<save-e2ee-password "password"))
               (p/then (fn [_]
                         (is (empty? @auth-read-calls))
                         (is (= [["refresh-from-state" "password"]] @encrypt-calls))
                         (is (= 1 (count @secret-calls)))
                         (is (= platform-map (:platform (first @secret-calls))))
                         (is (= "logseq-encrypted-password" (:key (first @secret-calls))))
                         (is (string? (:text (first @secret-calls))))
                         (is (empty? @file-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! worker-state/*state state-prev)
                            (done)))))))

(deftest save-e2ee-password-uses-native-storage-in-capacitor-runtime-test
  (async done
         (let [platform-map {:env {:runtime :browser
                                   :owner-source :capacitor}}
               state-prev @worker-state/*state
               native-calls (atom [])
               secret-calls (atom [])
               file-calls (atom [])
               encrypt-calls (atom [])]
           (reset! worker-state/*state (assoc state-prev :auth/refresh-token "refresh-from-state"))
           (-> (p/with-redefs [crypt/<encrypt-text-by-text-password (fn [refresh-token password]
                                                                      (swap! encrypt-calls conj [refresh-token password])
                                                                      {:cipher "payload"})
                               platform/current (fn [] platform-map)
                               ui-request/<request (fn [action payload _opts]
                                                     (swap! native-calls conj {:action action
                                                                               :payload payload})
                                                     (p/resolved {:supported? true}))
                               platform/save-secret-text! (fn [platform' key text]
                                                            (swap! secret-calls conj {:platform platform'
                                                                                      :key key
                                                                                      :text text})
                                                            (p/resolved nil))
                               platform/write-text! (fn [platform' path text]
                                                      (swap! file-calls conj {:platform platform'
                                                                              :path path
                                                                              :text text})
                                                      (p/resolved nil))]
                 (#'sync-crypt/<save-e2ee-password "password"))
               (p/then (fn [_]
                         (is (= [["refresh-from-state" "password"]] @encrypt-calls))
                         (is (= 1 (count @native-calls)))
                         (is (= :native-save-e2ee-password (:action (first @native-calls))))
                         (is (= "logseq-encrypted-password"
                                (get-in (first @native-calls) [:payload :key])))
                         (is (string? (get-in (first @native-calls) [:payload :encrypted-text])))
                         (is (empty? @secret-calls))
                         (is (empty? @file-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! worker-state/*state state-prev)
                            (done)))))))

(deftest save-e2ee-password-uses-secret-storage-in-node-runtime-test
  (async done
         (let [platform-map {:env {:runtime :node
                                   :owner-source :cli}}
               secret-calls (atom [])
               file-calls (atom [])
               auth-read-calls (atom [])
               encrypt-calls (atom [])]
           (-> (p/with-redefs [crypt/<encrypt-text-by-text-password (fn [refresh-token password]
                                                                      (swap! encrypt-calls conj [refresh-token password])
                                                                      {:cipher "payload"})
                               platform/current (fn [] platform-map)
                               platform/read-text! (fn [platform' path]
                                                     (swap! auth-read-calls conj {:platform platform'
                                                                                  :path path})
                                                     (p/resolved "{\"refresh-token\":\"refresh-from-auth-file\"}"))
                               platform/save-secret-text! (fn [platform' key text]
                                                            (swap! secret-calls conj {:platform platform'
                                                                                      :key key
                                                                                      :text text})
                                                            (p/resolved nil))
                               platform/write-text! (fn [platform' path text]
                                                      (swap! file-calls conj {:platform platform'
                                                                              :path path
                                                                              :text text})
                                                      (p/resolved nil))]
                 (#'sync-crypt/<save-e2ee-password "password"))
               (p/then (fn [_]
                         (is (= 1 (count @auth-read-calls)))
                         (is (= "~/logseq/auth.json" (:path (first @auth-read-calls))))
                         (is (= [["refresh-from-auth-file" "password"]] @encrypt-calls))
                         (is (= 1 (count @secret-calls)))
                         (is (= platform-map (:platform (first @secret-calls))))
                         (is (= "logseq-encrypted-password" (:key (first @secret-calls))))
                         (is (string? (:text (first @secret-calls))))
                         (is (empty? @file-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest electron-e2ee-password-cache-does-not-affect-cli-cache-test
  (async done
    (let [state-prev @worker-state/*state
          owner (atom :cli)
          secrets (atom {})
          cli-token "cli-refresh-token"
          electron-token "electron-refresh-token"
          password "graph-password"]
      (swap! worker-state/*state assoc :auth/refresh-token electron-token)
      (-> (p/with-redefs [platform/current (fn [] {:env {:runtime :node :owner-source @owner}})
                          platform/read-text! (fn [_platform _path]
                                                (p/resolved (js/JSON.stringify #js {:refresh-token cli-token})))
                          platform/save-secret-text! (fn [_platform key text]
                                                       (swap! secrets assoc key text)
                                                       (p/resolved nil))
                          platform/read-secret-text (fn [_platform key]
                                                      (p/resolved (get @secrets key)))
                          platform/delete-secret-text! (fn [_platform key]
                                                         (swap! secrets dissoc key)
                                                         (p/resolved nil))]
            (p/let [_ (#'sync-crypt/<save-e2ee-password password)
                    _ (reset! owner :electron)
                    _ (#'sync-crypt/<save-e2ee-password password)
                    electron-password (#'sync-crypt/<read-e2ee-password electron-token)
                    _ (reset! owner :cli)
                    cli-password (#'sync-crypt/<read-e2ee-password cli-token)
                    _ (reset! owner :electron)
                    _ (#'sync-crypt/<clear-e2ee-password!)
                    electron-text (#'sync-crypt/<read-e2ee-password-text electron-token)
                    _ (reset! owner :cli)
                    cli-password-after-clear (#'sync-crypt/<read-e2ee-password cli-token)]
              (is (= password electron-password cli-password cli-password-after-clear))
              (is (nil? electron-text))))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn []
                       (reset! worker-state/*state state-prev)
                       (done)))))))

(deftest electron-reuses-the-cached-e2ee-password-for-different-graphs
  (async done
    (let [state-prev @worker-state/*state
          encrypted (atom nil)
          first-graph (str (random-uuid))
          second-graph (str (random-uuid))
          account-key-pair {:public-key "test-public-key"
                            :encrypted-private-key (ldb/write-transit-str :test-encrypted-private-key)}]
      (swap! worker-state/*state assoc :auth/refresh-token "electron-session-token")
      (-> (p/with-redefs [platform/current (constantly {:env {:runtime :node :owner-source :electron}})
                          platform/read-text! (fn [& _]
                                                (p/resolved "{\"refresh-token\":\"separate-cli-file-token\"}"))
                          platform/save-secret-text! (fn [_platform _key text]
                                                       (p/resolved (reset! encrypted text)))
                          platform/read-secret-text (fn [_platform _key]
                                                      (p/resolved @encrypted))
                          platform/kv-set! (fn [& _] (p/resolved nil))
                          sync-crypt/e2ee-base (constantly "https://sync.example.test")
                          sync-crypt/<get-user-rsa-key-pair-raw (fn [_base] (p/resolved account-key-pair))
                          sync-crypt/<fetch-graph-encrypted-aes-key-raw
                          (fn [_base graph-id]
                            (p/resolved {:encrypted-aes-key (ldb/write-transit-str graph-id)}))
                          crypt/<decrypt-private-key
                          (fn [password _encrypted-private-key]
                            (is (= "e2ee-password" password))
                            (p/resolved :test-private-key))
                          crypt/<decrypt-aes-key (fn [_private-key graph-id] (p/resolved graph-id))
                          ui-request/<request
                          (fn [& _]
                            (p/rejected (ex-info "Unexpected E2EE password prompt" {})))]
            (p/let [_ (#'sync-crypt/<save-e2ee-password "e2ee-password")
                    first-key (sync-crypt/<fetch-graph-aes-key-for-download first-graph)
                    second-key (sync-crypt/<fetch-graph-aes-key-for-download second-graph)]
              (is (= [first-graph second-graph] [first-key second-key]))))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn []
                       (swap! @#'sync-crypt/*graph->aes-key dissoc first-graph second-graph)
                       (reset! worker-state/*state state-prev)
                       (done)))))))

(deftest save-e2ee-password-missing-refresh-token-in-auth-file-test
  (async done
         (let [platform-map {:env {:runtime :node
                                   :owner-source :cli}}
               encrypt-calls (atom 0)]
           (-> (p/with-redefs [platform/current (fn [] platform-map)
                               platform/read-text! (fn [_platform' _path]
                                                     (p/resolved "{\"refresh-token\":\"\"}"))
                               crypt/<encrypt-text-by-text-password (fn [_refresh-token _password]
                                                                      (swap! encrypt-calls inc)
                                                                      (p/rejected (ex-info "should-not-encrypt" {})))]
                 (#'sync-crypt/<save-e2ee-password "password"))
               (p/then (fn [_]
                         (is false "expected missing refresh-token failure")))
               (p/catch (fn [e]
                          (is (contains? #{:db-sync/missing-e2ee-password
                                           :missing-e2ee-password}
                                         (or (:code (ex-data e))
                                             (keyword (ex-message e)))))
                          (is (zero? @encrypt-calls))))
               (p/finally done)))))

(deftest read-e2ee-password-uses-secret-storage-in-browser-runtime-test
  (async done
         (let [platform-map {:env {:runtime :browser}}
               secret-calls (atom [])
               file-calls (atom [])]
           (-> (p/with-redefs [platform/current (fn [] platform-map)
                               platform/read-secret-text (fn [platform' key]
                                                           (swap! secret-calls conj {:platform platform'
                                                                                     :key key})
                                                           (p/resolved (ldb/write-transit-str {:cipher "payload"})))
                               platform/read-text! (fn [platform' path]
                                                     (swap! file-calls conj {:platform platform'
                                                                             :path path})
                                                     (p/resolved (ldb/write-transit-str {:cipher "legacy"})))
                               crypt/<decrypt-text-by-text-password (fn [_refresh-token _data]
                                                                      (p/resolved "decrypted-password"))]
                 (#'sync-crypt/<read-e2ee-password "refresh-token"))
               (p/then (fn [password]
                         (is (= "decrypted-password" password))
                         (is (= 1 (count @secret-calls)))
                         (is (= "logseq-encrypted-password" (:key (first @secret-calls))))
                         (is (empty? @file-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest read-e2ee-password-uses-native-storage-in-capacitor-runtime-test
  (async done
         (let [platform-map {:env {:runtime :browser
                                   :owner-source :capacitor}}
               native-calls (atom [])
               secret-calls (atom [])
               file-calls (atom [])]
           (-> (p/with-redefs [platform/current (fn [] platform-map)
                               ui-request/<request (fn [action payload _opts]
                                                     (swap! native-calls conj {:action action
                                                                               :payload payload})
                                                     (p/resolved {:supported? true
                                                                  :encrypted-text (ldb/write-transit-str {:cipher "payload"})}))
                               platform/read-secret-text (fn [platform' key]
                                                           (swap! secret-calls conj {:platform platform'
                                                                                     :key key})
                                                           (p/resolved (ldb/write-transit-str {:cipher "legacy"})))
                               platform/read-text! (fn [platform' path]
                                                     (swap! file-calls conj {:platform platform'
                                                                             :path path})
                                                     (p/resolved (ldb/write-transit-str {:cipher "legacy"})))
                               crypt/<decrypt-text-by-text-password (fn [_refresh-token _data]
                                                                      (p/resolved "decrypted-password"))]
                 (#'sync-crypt/<read-e2ee-password "refresh-token"))
               (p/then (fn [password]
                         (is (= "decrypted-password" password))
                         (is (= [{:action :native-get-e2ee-password
                                  :payload {:key "logseq-encrypted-password"}}]
                                @native-calls))
                         (is (empty? @secret-calls))
                         (is (empty? @file-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest read-e2ee-password-uses-secret-storage-in-node-runtime-test
  (async done
         (let [platform-map {:env {:runtime :node
                                   :owner-source :cli}}
               secret-calls (atom [])
               file-calls (atom [])]
           (-> (p/with-redefs [platform/current (fn [] platform-map)
                               platform/read-secret-text (fn [platform' key]
                                                           (swap! secret-calls conj {:platform platform'
                                                                                     :key key})
                                                           (p/resolved (ldb/write-transit-str {:cipher "payload"})))
                               platform/read-text! (fn [platform' path]
                                                     (swap! file-calls conj {:platform platform'
                                                                             :path path})
                                                     (p/resolved (ldb/write-transit-str {:cipher "legacy"})))
                               crypt/<decrypt-text-by-text-password (fn [_refresh-token _data]
                                                                      (p/resolved "decrypted-password"))]
                 (#'sync-crypt/<read-e2ee-password "refresh-token"))
               (p/then (fn [password]
                         (is (= "decrypted-password" password))
                         (is (= 1 (count @secret-calls)))
                         (is (= "logseq-encrypted-password" (:key (first @secret-calls))))
                         (is (empty? @file-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest read-e2ee-password-uses-secret-storage-in-electron-runtime-test
  (async done
         (let [platform-map {:env {:runtime :node
                                   :owner-source :electron}}
               secret-calls (atom [])
               file-calls (atom [])]
           (-> (p/with-redefs [platform/current (fn [] platform-map)
                               platform/read-secret-text (fn [platform' key]
                                                           (swap! secret-calls conj {:platform platform'
                                                                                     :key key})
                                                           (p/resolved (ldb/write-transit-str {:cipher "payload"})))
                               platform/read-text! (fn [platform' path]
                                                     (swap! file-calls conj {:platform platform'
                                                                             :path path})
                                                     (p/resolved (ldb/write-transit-str {:cipher "legacy"})))
                               crypt/<decrypt-text-by-text-password (fn [_refresh-token _data]
                                                                      (p/resolved "decrypted-password"))]
                 (#'sync-crypt/<read-e2ee-password "refresh-token"))
               (p/then (fn [password]
                         (is (= "decrypted-password" password))
                         (is (= 1 (count @secret-calls)))
                         (is (= "logseq-electron-encrypted-password" (:key (first @secret-calls))))
                         (is (empty? @file-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest read-e2ee-password-browser-missing-secret-does-not-fallback-to-file-test
  (async done
         (let [platform-map {:env {:runtime :browser}}
               secret-read-calls (atom 0)
               file-read-calls (atom 0)]
           (-> (p/with-redefs [platform/current (fn [] platform-map)
                               platform/read-secret-text (fn [_platform' _key]
                                                           (swap! secret-read-calls inc)
                                                           (p/resolved nil))
                               platform/read-text! (fn [_platform' _path]
                                                     (swap! file-read-calls inc)
                                                     (p/resolved (ldb/write-transit-str {:cipher "legacy"})))
                               crypt/<decrypt-text-by-text-password (fn [_refresh-token _data]
                                                                      (p/rejected (ex-info "should-not-decrypt" {})))]
                 (#'sync-crypt/<read-e2ee-password "refresh-token"))
               (p/then (fn [_]
                         (is false "expected missing e2ee password failure")))
               (p/catch (fn [e]
                          (is (= 1 @secret-read-calls))
                          (is (zero? @file-read-calls))
                          (is (contains? #{:db-sync/missing-e2ee-password
                                           :missing-e2ee-password}
                                         (or (:code (ex-data e))
                                             (keyword (ex-message e)))))))
               (p/finally done)))))

(deftest read-e2ee-password-capacitor-missing-native-secret-does-not-fallback-to-worker-storage-test
  (async done
         (let [platform-map {:env {:runtime :browser
                                   :owner-source :capacitor}}
               native-read-calls (atom 0)
               secret-read-calls (atom 0)
               file-read-calls (atom 0)]
           (-> (p/with-redefs [platform/current (fn [] platform-map)
                               ui-request/<request (fn [action payload _opts]
                                                     (swap! native-read-calls inc)
                                                     (is (= :native-get-e2ee-password action))
                                                     (is (= {:key "logseq-encrypted-password"} payload))
                                                     (p/resolved {:supported? true
                                                                  :encrypted-text nil}))
                               platform/read-secret-text (fn [_platform' _key]
                                                           (swap! secret-read-calls inc)
                                                           (p/resolved (ldb/write-transit-str {:cipher "legacy"})))
                               platform/read-text! (fn [_platform' _path]
                                                     (swap! file-read-calls inc)
                                                     (p/resolved (ldb/write-transit-str {:cipher "legacy-file"})))
                               crypt/<decrypt-text-by-text-password (fn [_refresh-token _data]
                                                                      (p/rejected (ex-info "should-not-decrypt" {})))]
                 (#'sync-crypt/<read-e2ee-password "refresh-token"))
               (p/then (fn [_]
                         (is false "expected missing e2ee password failure")))
               (p/catch (fn [e]
                          (is (= 1 @native-read-calls))
                          (is (zero? @secret-read-calls))
                          (is (zero? @file-read-calls))
                          (is (contains? #{:db-sync/missing-e2ee-password
                                           :missing-e2ee-password}
                                         (or (:code (ex-data e))
                                             (keyword (ex-message e)))))))
               (p/finally done)))))

(deftest verify-and-save-e2ee-password-verifies-before-write-test
  (async done
         (let [save-calls (atom [])
               decrypt-calls (atom [])]
           (-> (p/with-redefs [platform/current (fn [] {:env {:runtime :node
                                                              :owner-source :cli}})
                               ldb/read-transit-str (fn [value]
                                                      (if (= value "encrypted-private-key")
                                                        :encrypted-private-key-payload
                                                        value))
                               crypt/<decrypt-private-key (fn [password encrypted-private-key]
                                                            (swap! decrypt-calls conj [password encrypted-private-key])
                                                            (p/resolved :private-key))
                               platform/read-text! (fn [_platform' _path]
                                                     (p/resolved "{\"refresh-token\":\"refresh-token\"}"))
                               crypt/<encrypt-text-by-text-password (fn [_refresh-token _password]
                                                                      {:cipher "password-payload"})
                               platform/save-secret-text! (fn [_platform' key text]
                                                            (swap! save-calls conj {:key key
                                                                                    :text text})
                                                            (p/resolved nil))
                               platform/write-text! (fn [& _]
                                                      (p/rejected (ex-info "should not use node file storage" {})))]
                 (#'sync-crypt/<verify-and-save-e2ee-password! "new-password"
                                                               "encrypted-private-key"))
               (p/then (fn [_]
                         (is (= [["new-password" :encrypted-private-key-payload]] @decrypt-calls))
                         (is (= 1 (count @save-calls)))
                         (is (= "logseq-encrypted-password" (:key (first @save-calls))))
                         (is (string? (:text (first @save-calls))))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest verify-and-save-e2ee-password-invalid-password-does-not-overwrite-test
  (async done
         (let [save-calls (atom 0)]
           (-> (p/with-redefs [platform/current (fn [] {:env {:runtime :node
                                                              :owner-source :cli}})
                               ldb/read-transit-str (fn [_] :encrypted-private-key-payload)
                               crypt/<decrypt-private-key (fn [_password _encrypted-private-key]
                                                            (p/rejected (ex-info "decrypt-private-key" {:code :invalid-password})))
                               platform/save-secret-text! (fn [_platform' _key _text]
                                                            (swap! save-calls inc)
                                                            (p/resolved nil))]
                 (#'sync-crypt/<verify-and-save-e2ee-password! "wrong-password"
                                                               "encrypted-private-key"))
               (p/then (fn [_]
                         (is false "expected verify failure")))
               (p/catch (fn [e]
                          (is (= "decrypt-private-key" (ex-message e)))
                          (is (zero? @save-calls))))
               (p/finally done)))))

(deftest verify-and-save-e2ee-password-invalid-server-user-keys-shape-test
  (async done
         (-> (p/with-redefs [platform/current (fn [] {:env {:runtime :node
                                                            :owner-source :cli}})
                             sync-crypt/e2ee-base (fn [] "https://example.com")
                             sync-crypt/<resolve-user-uuid (fn [] (p/resolved "user-1"))
                             sync-crypt/<get-item (fn [_k] (p/resolved nil))
                             sync-crypt/<fetch-user-rsa-key-pair-raw (fn [_base]
                                                                       (p/resolved :public-key))
                             crypt/<decrypt-private-key (fn [_password _encrypted-private-key]
                                                          (p/rejected (ex-info "should-not-decrypt" {})))]
               (#'sync-crypt/<verify-and-save-e2ee-password-from-server! "password"))
             (p/then (fn [_]
                       (is false "expected missing-field failure")))
             (p/catch (fn [e]
                        (let [data (ex-data e)]
                          (is (contains? #{:db-sync/missing-field :missing-field}
                                         (or (:code data)
                                             (keyword (ex-message e)))))
                          (is (= :encrypted-private-key (:field data)))
                          (is (not= ":public-key is not ISeqable" (ex-message e))))))
             (p/finally done))))

(deftest verify-and-save-e2ee-password-from-server-bypasses-cache-test
  (async done
         (let [cache-calls (atom 0)
               fetch-calls (atom 0)
               decrypt-calls (atom [])
               save-calls (atom [])]
           (-> (p/with-redefs [sync-crypt/e2ee-base (fn [] "https://example.com")
                               sync-crypt/<get-user-rsa-key-pair-raw
                               (fn [_base]
                                 (swap! cache-calls inc)
                                 (p/resolved {:public-key "public-key-old"
                                              :encrypted-private-key "encrypted-private-key-old"}))
                               sync-crypt/<fetch-user-rsa-key-pair-raw
                               (fn [_base]
                                 (swap! fetch-calls inc)
                                 (p/resolved {:public-key "public-key-current"
                                              :encrypted-private-key "encrypted-private-key-current"}))
                               ldb/read-transit-str identity
                               crypt/<decrypt-private-key
                               (fn [password encrypted-private-key]
                                 (swap! decrypt-calls conj [password encrypted-private-key])
                                 (p/resolved :private-key))
                               sync-crypt/<save-e2ee-password
                               (fn [password]
                                 (swap! save-calls conj password)
                                 (p/resolved nil))]
                 (#'sync-crypt/<verify-and-save-e2ee-password-from-server! "current-password"))
               (p/then (fn [private-key]
                         (is (= :private-key private-key))
                         (is (zero? @cache-calls))
                         (is (= 1 @fetch-calls))
                         (is (= [["current-password" "encrypted-private-key-current"]]
                                @decrypt-calls))
                         (is (= ["current-password"] @save-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest ensure-user-rsa-keys-saves-new-ui-password-test
  (async done
         (let [upload-calls (atom [])
               save-calls (atom [])]
           (-> (p/with-redefs [sync-crypt/e2ee-base (fn [] "http://base")
                               sync-crypt/<resolve-user-uuid (fn []
                                                               (p/resolved "user-1"))
                               sync-crypt/<fetch-user-rsa-key-pair-raw (fn [_base]
                                                                         (p/resolved nil))
                               sync-crypt/<upload-user-rsa-key-pair! (fn [base public-key encrypted-private-key]
                                                                       (swap! upload-calls conj [base public-key encrypted-private-key])
                                                                       (p/resolved {:public-key public-key
                                                                                    :encrypted-private-key encrypted-private-key}))
                               sync-crypt/<save-e2ee-password (fn [password]
                                                                (swap! save-calls conj password)
                                                                (p/resolved nil))
                               platform/current (fn [] {:env {:runtime :browser}})
                               platform/kv-get (fn [_platform' _k]
                                                 (p/resolved nil))
                               platform/kv-set! (fn [_platform' _k _value]
                                                  (p/resolved nil))
                               ui-request/<request (fn [action payload & _opts]
                                                     (is (= :request-e2ee-password action))
                                                     (is (= {:reason :generate-user-rsa-key-pair} payload))
                                                     (p/resolved {:password "new-password"}))
                               crypt/<generate-rsa-key-pair (fn []
                                                              (p/resolved {:publicKey :public-key
                                                                           :privateKey :private-key}))
                               crypt/<encrypt-private-key (fn [password private-key]
                                                            (is (= "new-password" password))
                                                            (is (= :private-key private-key))
                                                            (p/resolved :encrypted-private-key))
                               crypt/<export-public-key (fn [public-key]
                                                          (is (= :public-key public-key))
                                                          (p/resolved :exported-public-key))
                               ldb/write-transit-str pr-str]
                 (sync-crypt/ensure-user-rsa-keys!))
               (p/then (fn [result]
                         (is (= "new-password" (:password result)))
                         (is (= [["http://base"
                                  (pr-str :exported-public-key)
                                  (pr-str :encrypted-private-key)]]
                                @upload-calls))
                         (is (= ["new-password"] @save-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest ensure-user-rsa-keys-deduplicates-concurrent-new-user-password-request-test
  (async done
         (let [ui-calls (atom 0)
               upload-calls (atom [])
               save-calls (atom [])]
           (-> (p/with-redefs [sync-crypt/e2ee-base (fn [] "http://base")
                               sync-crypt/<resolve-user-uuid (fn []
                                                               (p/resolved "user-1"))
                               sync-crypt/<fetch-user-rsa-key-pair-raw (fn [_base]
                                                                         (p/let [_ (p/delay 10)]
                                                                           nil))
                               sync-crypt/<upload-user-rsa-key-pair! (fn [base public-key encrypted-private-key]
                                                                       (swap! upload-calls conj [base public-key encrypted-private-key])
                                                                       (p/resolved {:public-key public-key
                                                                                    :encrypted-private-key encrypted-private-key}))
                               sync-crypt/<save-e2ee-password (fn [password]
                                                                (swap! save-calls conj password)
                                                                (p/resolved nil))
                               platform/current (fn [] {:env {:runtime :browser}})
                               platform/kv-get (fn [_platform' _k]
                                                 (p/resolved nil))
                               platform/kv-set! (fn [_platform' _k _value]
                                                  (p/resolved nil))
                               ui-request/<request (fn [action payload & _opts]
                                                     (is (= :request-e2ee-password action))
                                                     (is (= {:reason :generate-user-rsa-key-pair} payload))
                                                     (swap! ui-calls inc)
                                                     (p/resolved {:password "new-password"}))
                               crypt/<generate-rsa-key-pair (fn []
                                                              (p/resolved {:publicKey :public-key
                                                                           :privateKey :private-key}))
                               crypt/<encrypt-private-key (fn [password private-key]
                                                            (is (= "new-password" password))
                                                            (is (= :private-key private-key))
                                                            (p/resolved :encrypted-private-key))
                               crypt/<export-public-key (fn [public-key]
                                                          (is (= :public-key public-key))
                                                          (p/resolved :exported-public-key))
                               ldb/write-transit-str pr-str]
                 (let [task-1 (sync-crypt/ensure-user-rsa-keys!)
                       task-2 (sync-crypt/ensure-user-rsa-keys!)]
                   (p/all [task-1 task-2])))
               (p/then (fn [results]
                         (is (= 2 (count results)))
                         (is (= 1 @ui-calls))
                         (is (= 1 (count @upload-calls)))
                         (is (= ["new-password"] @save-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally done)))))

(deftest decrypt-private-key-headless-ignores-config-e2ee-password-test
  (async done
         (let [old-sync-config @worker-state/*db-sync-config
               old-state @worker-state/*state]
           (reset! worker-state/*db-sync-config {:e2ee-password "legacy-config-password"
                                                 :auth-token "legacy-auth-token"})
           (swap! worker-state/*state assoc :auth/refresh-token nil)
           (-> (p/with-redefs [platform/current (fn [] {:env {:runtime :node
                                                              :owner-source :cli}})
                               ldb/read-transit-str (fn [_] :encrypted-private-key)
                               crypt/<decrypt-private-key (fn [_password _encrypted-private-key]
                                                            (p/rejected (ex-info "should-not-use-config-password" {})))
                               ui-request/<request (fn [_action _payload _opts]
                                                     (p/rejected (ex-info "should-not-request-ui-in-headless" {})))]
                 (#'sync-crypt/<decrypt-private-key "encrypted-private-key-str"))
               (p/then (fn [_]
                         (is false "expected missing e2ee password failure")))
               (p/catch (fn [e]
                          (is (contains? #{:db-sync/missing-e2ee-password
                                           :missing-e2ee-password}
                                         (or (:code (ex-data e))
                                             (keyword (ex-message e)))))))
               (p/finally (fn []
                            (reset! worker-state/*db-sync-config old-sync-config)
                            (reset! worker-state/*state old-state)
                            (done)))))))

(deftest decrypt-private-key-browser-fallback-does-not-log-missing-persisted-password-test
  (async done
         (let [old-state @worker-state/*state
               fail-calls (atom [])
               decrypt-calls (atom [])
               save-calls (atom [])]
           (reset! worker-state/*state (assoc old-state :auth/refresh-token "refresh-token"))
           (-> (p/with-redefs [platform/current (fn [] {:env {:runtime :browser}})
                               platform/read-secret-text (fn [_platform' _key]
                                                           (p/resolved nil))
                               platform/read-text! (fn [_platform' _path]
                                                     (p/rejected (ex-info "should-not-read-browser-file" {})))
                               ui-request/<request (fn [_action payload _opts]
                                                     (is (= {:reason :decrypt-user-rsa-private-key} payload))
                                                     (p/resolved {:password "ui-password"}))
                               sync-crypt/fail-missing-e2ee-password! (fn [data]
                                                                       (swap! fail-calls conj data)
                                                                       (throw (ex-info "missing-e2ee-password" data)))
                               ldb/read-transit-str (fn [_] :encrypted-private-key)
                               crypt/<decrypt-private-key (fn [password encrypted-private-key]
                                                            (swap! decrypt-calls conj [password encrypted-private-key])
                                                            (p/resolved :private-key))
                               crypt/<encrypt-text-by-text-password (fn [refresh-token password]
                                                                      (swap! save-calls conj [:encrypt refresh-token password])
                                                                      {:cipher "password-payload"})
                               platform/save-secret-text! (fn [_platform' key text]
                                                            (swap! save-calls conj [:save key text])
                                                            (p/resolved nil))]
                 (#'sync-crypt/<decrypt-private-key "encrypted-private-key-str"))
               (p/then (fn [private-key]
                         (is (= :private-key private-key))
                         (is (= [["ui-password" :encrypted-private-key]] @decrypt-calls))
                         (is (= 2 (count @save-calls)))
                         (is (empty? @fail-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (reset! worker-state/*state old-state)
                            (done)))))))

(deftest decrypt-private-key-capacitor-missing-native-secret-prompts-and-saves-test
  (async done
         (let [old-state @worker-state/*state
               fail-calls (atom [])
               decrypt-calls (atom [])
               ui-calls (atom [])
               save-calls (atom [])]
           (reset! worker-state/*state (assoc old-state :auth/refresh-token "refresh-token"))
           (-> (p/with-redefs [platform/current (fn [] {:env {:runtime :browser
                                                              :owner-source :capacitor}})
                               platform/read-secret-text (fn [_platform' _key]
                                                           (p/rejected (ex-info "should-not-read-worker-secret" {})))
                               platform/save-secret-text! (fn [_platform' _key _text]
                                                            (p/rejected (ex-info "should-not-save-worker-secret" {})))
                               platform/read-text! (fn [_platform' _path]
                                                     (p/rejected (ex-info "should-not-read-browser-file" {})))
                               ui-request/<request (fn [action payload & _opts]
                                                     (swap! ui-calls conj {:action action
                                                                           :payload payload})
                                                     (case action
                                                       :native-get-e2ee-password
                                                       (p/resolved {:supported? true
                                                                    :encrypted-text nil})

                                                       :request-e2ee-password
                                                       (p/resolved {:password "ui-password"})

                                                       :native-save-e2ee-password
                                                       (do
                                                         (swap! save-calls conj payload)
                                                         (p/resolved {:supported? true}))))
                               sync-crypt/fail-missing-e2ee-password! (fn [data]
                                                                       (swap! fail-calls conj data)
                                                                       (throw (ex-info "missing-e2ee-password" data)))
                               ldb/read-transit-str (fn [_] :encrypted-private-key)
                               crypt/<decrypt-private-key (fn [password encrypted-private-key]
                                                            (swap! decrypt-calls conj [password encrypted-private-key])
                                                            (p/resolved :private-key))
                               crypt/<encrypt-text-by-text-password (fn [refresh-token password]
                                                                      {:cipher [refresh-token password]})
                               ldb/write-transit-str pr-str]
                 (#'sync-crypt/<decrypt-private-key "encrypted-private-key-str"))
               (p/then (fn [private-key]
                         (is (= :private-key private-key))
                         (is (= [{:action :native-get-e2ee-password
                                  :payload {:key "logseq-encrypted-password"}}
                                 {:action :request-e2ee-password
                                  :payload {:reason :decrypt-user-rsa-private-key}}
                                 {:action :native-save-e2ee-password
                                  :payload {:key "logseq-encrypted-password"
                                            :encrypted-text (pr-str {:cipher ["refresh-token" "ui-password"]})}}]
                                @ui-calls))
                         (is (= [["ui-password" :encrypted-private-key]] @decrypt-calls))
                         (is (= [{:key "logseq-encrypted-password"
                                  :encrypted-text (pr-str {:cipher ["refresh-token" "ui-password"]})}]
                                @save-calls))
                         (is (empty? @fail-calls))))
               (p/catch (fn [e]
                          (is false (str e " ui-calls=" (pr-str @ui-calls)))))
               (p/finally (fn []
                            (reset! worker-state/*state old-state)
                            (done)))))))

(deftest decrypt-private-key-capacitor-wrong-ui-password-prompts-once-test
  (async done
         (let [old-state @worker-state/*state
               ui-calls (atom [])
               save-calls (atom [])]
           (reset! worker-state/*state (assoc old-state :auth/refresh-token "refresh-token"))
           (-> (p/with-redefs [platform/current (fn [] {:env {:runtime :browser
                                                              :owner-source :capacitor}})
                               ui-request/<request (fn [action payload & _opts]
                                                     (swap! ui-calls conj {:action action
                                                                           :payload payload})
                                                     (case action
                                                       :native-get-e2ee-password
                                                       (p/resolved {:supported? true
                                                                    :encrypted-text nil})

                                                       :request-e2ee-password
                                                       (p/resolved {:password "wrong-password"})

                                                       :native-save-e2ee-password
                                                       (do
                                                         (swap! save-calls conj payload)
                                                         (p/resolved {:supported? true}))))
                               ldb/read-transit-str (fn [_] :encrypted-private-key)
                               crypt/<decrypt-private-key (fn [_password _encrypted-private-key]
                                                            (p/rejected (ex-info "decrypt-private-key" {})))
                               crypt/<encrypt-text-by-text-password (fn [_refresh-token _password]
                                                                      {:cipher "should-not-save"})]
                 (#'sync-crypt/<decrypt-private-key "encrypted-private-key-str"))
               (p/then (fn [_]
                         (is false "expected decrypt-private-key failure")))
               (p/catch (fn [e]
                          (is (= "decrypt-private-key" (ex-message e)))
                          (is (= [{:action :native-get-e2ee-password
                                   :payload {:key "logseq-encrypted-password"}}
                                  {:action :request-e2ee-password
                                   :payload {:reason :decrypt-user-rsa-private-key}}]
                                 @ui-calls))
                          (is (empty? @save-calls))))
               (p/finally (fn []
                            (reset! worker-state/*state old-state)
                            (done)))))))

(deftest preflight-upload-does-not-retry-rejected-password-request-test
  (async done
         (let [old-state @worker-state/*state
               get-pair-calls (atom 0)
               clear-cache-calls (atom 0)
               ui-calls (atom [])]
           (reset! worker-state/*state (assoc old-state :auth/refresh-token "current-refresh-token"))
           (-> (p/with-redefs [sync-crypt/e2ee-base (fn [] "https://sync.example.test")
                               sync-crypt/<resolve-user-uuid (fn []
                                                               (p/resolved "user-1"))
                               sync-crypt/<get-user-rsa-key-pair-raw
                               (fn [_base]
                                 (swap! get-pair-calls inc)
                                 (p/resolved {:public-key "public-key"
                                              :encrypted-private-key "encrypted-private-key"}))
                               sync-crypt/<clear-user-rsa-key-pair-cache!
                               (fn [_base _user-id]
                                 (swap! clear-cache-calls inc)
                                 (p/resolved nil))
                               sync-crypt/<import-public-key (fn [_public-key]
                                                               (p/resolved :public-key))
                               platform/current (fn [] {:env {:runtime :node
                                                              :owner-source :electron}})
                               platform/read-secret-text (fn [_platform' _key]
                                                           (p/resolved "stored-password"))
                               ldb/read-transit-str identity
                               crypt/<decrypt-text-by-text-password
                               (fn [_refresh-token _data]
                                 (p/rejected (ex-info "decrypt-text-by-text-password" {})))
                               ui-request/<request
                               (fn [action payload & _opts]
                                 (swap! ui-calls conj {:action action :payload payload})
                                 (p/rejected (ex-info "cancelled" {:code :ui-request-rejected})))]
                 (sync-crypt/<preflight-upload-e2ee! "logseq_db_demo" true))
               (p/then (fn [_]
                         (is false "expected rejected password request")))
               (p/catch (fn [error]
                          (is (= :ui-request-rejected (:code (ex-data error))))
                          (is (= 1 @get-pair-calls))
                          (is (zero? @clear-cache-calls))
                          (is (= [{:action :request-e2ee-password
                                   :payload {:reason :decrypt-user-rsa-private-key}}]
                                 @ui-calls))))
               (p/finally (fn []
                            (reset! worker-state/*state old-state)
                            (done)))))))

(deftest preflight-upload-reuses-invalid-ui-password-after-cache-refresh-test
  (async done
         (let [old-state @worker-state/*state
               get-pair-calls (atom 0)
               clear-cache-calls (atom 0)
               ui-calls (atom [])]
           (reset! worker-state/*state (assoc old-state :auth/refresh-token "current-refresh-token"))
           (-> (p/with-redefs [sync-crypt/e2ee-base (fn [] "https://sync.example.test")
                               sync-crypt/<resolve-user-uuid (fn []
                                                               (p/resolved "user-1"))
                               sync-crypt/<get-user-rsa-key-pair-raw
                               (fn [_base]
                                 (swap! get-pair-calls inc)
                                 (p/resolved {:public-key "public-key"
                                              :encrypted-private-key "encrypted-private-key"}))
                               sync-crypt/<clear-user-rsa-key-pair-cache!
                               (fn [_base _user-id]
                                 (swap! clear-cache-calls inc)
                                 (p/resolved nil))
                               sync-crypt/<import-public-key (fn [_public-key]
                                                               (p/resolved :public-key))
                               platform/current (fn [] {:env {:runtime :node
                                                              :owner-source :electron}})
                               platform/read-secret-text (fn [_platform' _key]
                                                           (p/resolved "stored-password"))
                               ldb/read-transit-str identity
                               crypt/<decrypt-text-by-text-password
                               (fn [_refresh-token _data]
                                 (p/rejected (ex-info "decrypt-text-by-text-password" {})))
                               crypt/<decrypt-private-key
                               (fn [_password _encrypted-private-key]
                                 (p/rejected (ex-info "decrypt-private-key" {:invalid-password? true})))
                               ui-request/<request
                               (fn [action payload & _opts]
                                 (swap! ui-calls conj {:action action :payload payload})
                                 (p/resolved {:password "wrong-password"}))]
                 (sync-crypt/<preflight-upload-e2ee! "logseq_db_demo" true))
               (p/then (fn [_]
                         (is false "expected invalid password rejection")))
               (p/catch (fn [error]
                          (is (= :db-sync/invalid-e2ee-password (:code (ex-data error))))
                          (is (= 2 @get-pair-calls))
                          (is (= 1 @clear-cache-calls))
                          (is (= [{:action :request-e2ee-password
                                   :payload {:reason :decrypt-user-rsa-private-key}}]
                                 @ui-calls))))
               (p/finally (fn []
                            (reset! worker-state/*state old-state)
                            (done)))))))

(deftest preflight-upload-reuses-ui-password-with-refreshed-rsa-key-test
  (async done
         (let [old-state @worker-state/*state
               get-pair-calls (atom 0)
               ui-calls (atom [])
               save-calls (atom [])]
           (reset! worker-state/*state (assoc old-state :auth/refresh-token "current-refresh-token"))
           (-> (p/with-redefs [sync-crypt/e2ee-base (fn [] "https://sync.example.test")
                               sync-crypt/<resolve-user-uuid (fn []
                                                               (p/resolved "user-1"))
                               sync-crypt/<get-user-rsa-key-pair-raw
                               (fn [_base]
                                 (let [call (swap! get-pair-calls inc)]
                                   (p/resolved {:public-key (str "public-key-" call)
                                                :encrypted-private-key (if (= 1 call)
                                                                         "encrypted-private-key-old"
                                                                         "encrypted-private-key-current")})))
                               sync-crypt/<clear-user-rsa-key-pair-cache!
                               (fn [_base _user-id]
                                 (p/resolved nil))
                               sync-crypt/<import-public-key (fn [public-key]
                                                               (p/resolved public-key))
                               sync-crypt/<save-e2ee-password (fn [password]
                                                               (swap! save-calls conj password)
                                                               (p/resolved nil))
                               platform/current (fn [] {:env {:runtime :node
                                                              :owner-source :electron}})
                               platform/read-secret-text (fn [_platform' _key]
                                                           (p/resolved "stored-password"))
                               ldb/read-transit-str identity
                               crypt/<decrypt-text-by-text-password
                               (fn [_refresh-token _data]
                                 (p/rejected (ex-info "decrypt-text-by-text-password" {})))
                               crypt/<decrypt-private-key
                               (fn [password encrypted-private-key]
                                 (if (and (= "current-password" password)
                                          (= "encrypted-private-key-current" encrypted-private-key))
                                   (p/resolved :private-key-current)
                                   (p/rejected (ex-info "decrypt-private-key" {:invalid-password? true}))))
                               ui-request/<request
                               (fn [action payload & _opts]
                                 (swap! ui-calls conj {:action action :payload payload})
                                 (p/resolved {:password "current-password"}))]
                 (sync-crypt/<preflight-upload-e2ee! "logseq_db_demo" true))
               (p/then (fn [result]
                         (is (nil? result))
                         (is (= 2 @get-pair-calls))
                         (is (= [{:action :request-e2ee-password
                                  :payload {:reason :decrypt-user-rsa-private-key}}]
                                @ui-calls))
                         (is (= ["current-password"] @save-calls))))
               (p/catch (fn [error]
                          (is false (str error))))
               (p/finally (fn []
                            (reset! worker-state/*state old-state)
                            (done)))))))

(deftest preflight-upload-does-not-save-unverified-ui-password-after-cache-refresh-test
  (async done
         (let [old-state @worker-state/*state
               get-pair-calls (atom 0)
               clear-cache-calls (atom 0)
               ui-calls (atom [])
               save-calls (atom [])]
           (reset! worker-state/*state (assoc old-state :auth/refresh-token "current-refresh-token"))
           (-> (p/with-redefs [sync-crypt/e2ee-base (fn [] "https://sync.example.test")
                               sync-crypt/<resolve-user-uuid (fn []
                                                               (p/resolved "user-1"))
                               sync-crypt/<get-user-rsa-key-pair-raw
                               (fn [_base]
                                 (let [call (swap! get-pair-calls inc)]
                                   (p/resolved {:public-key (str "public-key-" call)
                                                :encrypted-private-key (if (= 1 call)
                                                                         "encrypted-private-key-old"
                                                                         "encrypted-private-key-current")})))
                               sync-crypt/<clear-user-rsa-key-pair-cache!
                               (fn [_base _user-id]
                                 (swap! clear-cache-calls inc)
                                 (p/resolved nil))
                               sync-crypt/<import-public-key (fn [public-key]
                                                               (p/resolved public-key))
                               sync-crypt/<save-e2ee-password (fn [password]
                                                               (swap! save-calls conj password)
                                                               (p/resolved nil))
                               platform/current (fn [] {:env {:runtime :node
                                                              :owner-source :electron}})
                               platform/read-secret-text (fn [_platform' _key]
                                                           (p/resolved "stored-password"))
                               ldb/read-transit-str identity
                               crypt/<decrypt-text-by-text-password
                               (fn [_refresh-token _data]
                                 (p/resolved "persisted-password"))
                               crypt/<decrypt-private-key
                               (fn [password encrypted-private-key]
                                 (if (and (= "persisted-password" password)
                                          (= "encrypted-private-key-current" encrypted-private-key))
                                   (p/resolved :private-key-current)
                                   (p/rejected (ex-info "decrypt-private-key" {:invalid-password? true}))))
                               ui-request/<request
                               (fn [action payload & _opts]
                                 (swap! ui-calls conj {:action action :payload payload})
                                 (p/resolved {:password "wrong-password"}))]
                 (sync-crypt/<preflight-upload-e2ee! "logseq_db_demo" true))
               (p/then (fn [_]
                         (is false "expected invalid password rejection")))
               (p/catch (fn [error]
                          (is (= :db-sync/invalid-e2ee-password (:code (ex-data error))))
                          (is (= 2 @get-pair-calls))
                          (is (= 1 @clear-cache-calls))
                          (is (= [{:action :request-e2ee-password
                                   :payload {:reason :decrypt-user-rsa-private-key}}]
                                 @ui-calls))
                          (is (empty? @save-calls))))
               (p/finally (fn []
                            (reset! worker-state/*state old-state)
                            (done)))))))

(deftest ensure-graph-aes-key-uses-platform-kv-adapters-test
  (async done
         (let [fetch-prev js/fetch
               state-prev @worker-state/*state
               graph-id (str (random-uuid))
               expected-key (str "rtc-encrypted-aes-key###" graph-id)
               platform-map {:runtime :test}
               current-calls (atom 0)
               kv-get-calls (atom [])
               kv-set-calls (atom [])]
           (reset! worker-state/*state (assoc state-prev :auth/id-token "token"))
           (set! js/fetch
                 (fn [url _opts]
                   (cond
                     (string/includes? url "/e2ee/user-keys")
                     (js/Promise.resolve
                      #js {:ok true
                           :text (fn []
                                   (js/Promise.resolve
                                    "{\"public-key\":\"public-key\",\"encrypted-private-key\":\"encrypted-private-key\"}"))})

                     (string/includes? url (str "/e2ee/graphs/" graph-id "/aes-key"))
                     (js/Promise.resolve
                      #js {:ok true
                           :text (fn []
                                   (js/Promise.resolve
                                    "{\"encrypted-aes-key\":\"remote-encrypted\"}"))})

                     :else
                     (js/Promise.resolve
                      #js {:ok false
                           :status 404
                           :text (fn [] (js/Promise.resolve "{\"message\":\"not-found\"}"))}))))
           (-> (p/with-redefs [sync-crypt/graph-e2ee? (fn [_repo] true)
                               sync-crypt/e2ee-base (fn [] "https://example.com")
                               worker-state/get-id-token (fn [] "token")
                               worker-util/parse-jwt (fn [_] {:sub "user-1"})
                               sync-crypt/<decrypt-private-key (fn [_]
                                                                 (p/resolved :private-key))
                               crypt/<import-public-key (fn [_]
                                                          (p/resolved :public-key))
                               crypt/<decrypt-aes-key (fn [_private-key encrypted]
                                                        (p/resolved (str "aes:" encrypted)))
                               ldb/read-transit-str (fn [value] value)
                               platform/current (fn []
                                                  (swap! current-calls inc)
                                                  platform-map)
                               platform/kv-get (fn [platform' k]
                                                 (swap! kv-get-calls conj {:platform platform' :key k})
                                                 (p/resolved nil))
                               platform/kv-set! (fn [platform' k value]
                                                  (swap! kv-set-calls conj {:platform platform' :key k :value value})
                                                  (p/resolved nil))]
                 (sync-crypt/<ensure-graph-aes-key "repo-1" graph-id))
               (p/then (fn [aes-key]
                         (is (= "aes:remote-encrypted" aes-key))
                         (is (some #(= {:platform platform-map
                                        :key expected-key}
                                       %)
                                   @kv-get-calls))
                         (is (some #(= {:platform platform-map
                                        :key expected-key
                                        :value "remote-encrypted"}
                                       %)
                                   @kv-set-calls))
                         (is (pos? @current-calls))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (set! js/fetch fetch-prev)
                            (reset! worker-state/*state state-prev)
                            (done)))))))

(deftest fetch-graph-aes-key-for-download-uses-platform-kv-clear-test
  (async done
         (let [fetch-prev js/fetch
               state-prev @worker-state/*state
               graph-id (str (random-uuid))
               expected-key (str "rtc-encrypted-aes-key###" graph-id)
               platform-map {:runtime :test}
               kv-set-calls (atom [])]
           (reset! worker-state/*state (assoc state-prev :auth/id-token "token"))
           (set! js/fetch
                 (fn [url _opts]
                   (cond
                     (string/includes? url "/e2ee/user-keys")
                     (js/Promise.resolve
                      #js {:ok true
                           :text (fn []
                                   (js/Promise.resolve
                                    "{\"public-key\":\"public-key\",\"encrypted-private-key\":\"encrypted-private-key\"}"))})

                     (string/includes? url (str "/e2ee/graphs/" graph-id "/aes-key"))
                     (js/Promise.resolve
                      #js {:ok true
                           :text (fn []
                                   (js/Promise.resolve
                                    "{\"encrypted-aes-key\":\"remote-encrypted\"}"))})

                     :else
                     (js/Promise.resolve
                      #js {:ok false
                           :status 404
                           :text (fn [] (js/Promise.resolve "{\"message\":\"not-found\"}"))}))))
           (-> (p/with-redefs [sync-crypt/e2ee-base (fn [] "https://example.com")
                               worker-state/get-id-token (fn [] "token")
                               worker-util/parse-jwt (fn [_] {:sub "user-1"})
                               sync-crypt/<decrypt-private-key (fn [_]
                                                                 (p/resolved :private-key))
                               crypt/<decrypt-aes-key (fn [_private-key encrypted]
                                                        (p/resolved (str "aes:" encrypted)))
                               ldb/read-transit-str (fn [value] value)
                               platform/current (fn [] platform-map)
                               platform/kv-get (fn [_platform' _k]
                                                 (p/resolved nil))
                               platform/kv-set! (fn [platform' k value]
                                                  (swap! kv-set-calls conj {:platform platform'
                                                                            :key k
                                                                            :value value})
                                                  (p/resolved nil))]
                 (sync-crypt/<fetch-graph-aes-key-for-download graph-id))
               (p/then (fn [aes-key]
                         (is (= "aes:remote-encrypted" aes-key))
                         (is (= [{:platform platform-map :key expected-key :value nil}
                                 {:platform platform-map :key expected-key :value "remote-encrypted"}]
                                (filterv #(= expected-key (:key %)) @kv-set-calls)))))
               (p/catch (fn [e]
                          (is false (str e))))
               (p/finally (fn []
                            (set! js/fetch fetch-prev)
                            (reset! worker-state/*state state-prev)
                            (done)))))))

;; bb dev:test -v frontend.worker.sync.crypt-test works, however bb dev:lint-and-test failed
(deftest decrypt-snapshot-datoms-test
  (async done
         (set! sync-crypt/<decrypt-snapshot-datoms-batch decrypt-snapshot-datoms-batch-orig)
         (-> (p/let [aes-key (crypt/<generate-aes-key)
                     encrypted-title (<encrypt-text-for-snapshot aes-key "Title")
                     encrypted-name (<encrypt-text-for-snapshot aes-key "name")
                     datoms [{:e 1 :a :block/title :v encrypted-title :tx 1000 :added true}
                             {:e 1 :a :block/name :v encrypted-name :tx 1000 :added true}]
                     decrypted (sync-crypt/<decrypt-snapshot-datoms-batch aes-key datoms)]
               (is (= "Title" (:v (first decrypted))))
               (is (= "name" (:v (second decrypted))))
               (done))
             (p/catch (fn [e]
                        (is false (str e))
                        (done))))))

(deftest ^:fix-me decrypt-snapshot-rows-test
  (async done
         (-> (p/let [aes-key (crypt/<generate-aes-key)
                     encrypted-title (<encrypt-text-for-snapshot aes-key "Title")
                     encrypted-name (<encrypt-text-for-snapshot aes-key "name")
                     raw-content (ldb/write-transit-str
                                  {:keys [[1 :block/title encrypted-title 1000]
                                          [1 :block/title encrypted-name 1000]]})
                     rows [["addr-1" raw-content nil]]
                     [[_ decrypted-content _]] (sync-crypt/<decrypt-snapshot-rows-batch aes-key rows)
                     keys (:keys (ldb/read-transit-str decrypted-content))]
               (is (= "Title" (nth (first keys) 2)))
               (is (= "name" (nth (second keys) 2)))
               (done))
             (p/catch (fn [e]
                        (is false (str e))
                        (done))))))

(deftest fetch-graph-aes-key-for-download-retries-with-fresh-rsa-key-pair-test
  (async done
         (let [clear-user-rsa-cache-calls* (atom 0)
               get-pair-calls* (atom 0)]
           (-> (p/with-redefs [sync-crypt/e2ee-base (fn [] "https://sync.example.test")
                               sync-crypt/get-user-uuid (fn [] "user-1")
                               sync-crypt/<clear-item! (fn [_] (p/resolved nil))
                               sync-crypt/<set-item! (fn [_ _] (p/resolved nil))
                               sync-crypt/<clear-user-rsa-key-pair-cache! (fn [_base _user-id]
                                                                            (swap! clear-user-rsa-cache-calls* inc)
                                                                            (p/resolved nil))
                               sync-crypt/<get-user-rsa-key-pair-raw (fn [_base]
                                                                       (swap! get-pair-calls* inc)
                                                                       (if (= 1 @get-pair-calls*)
                                                                         (p/resolved {:public-key "pk-old"
                                                                                      :encrypted-private-key "enc-old"})
                                                                         (p/resolved {:public-key "pk-new"
                                                                                      :encrypted-private-key "enc-new"})))
                               sync-crypt/<decrypt-private-key (fn [encrypted-private-key]
                                                                 (p/resolved
                                                                  (case encrypted-private-key
                                                                    "enc-old" :private-key-old
                                                                    "enc-new" :private-key-new
                                                                    :private-key-unknown)))
                               sync-crypt/<fetch-graph-encrypted-aes-key-raw (fn [_base _graph-id]
                                                                               (p/resolved {:encrypted-aes-key
                                                                                            (ldb/write-transit-str "encrypted-aes")}))
                               crypt/<decrypt-aes-key (fn [private-key encrypted-aes-key]
                                                        (if (= :private-key-old private-key)
                                                          (p/rejected (ex-info "decrypt-aes-key" {}))
                                                          (p/resolved [:aes-key private-key encrypted-aes-key])))]
                 (sync-crypt/<fetch-graph-aes-key-for-download "graph-1"))
               (p/then (fn [result]
                         (is (= [:aes-key :private-key-new "encrypted-aes"] result))
                         (is (= 1 @clear-user-rsa-cache-calls*))
                         (is (= 2 @get-pair-calls*))
                         (done)))
               (p/catch (fn [e]
                          (is false (str e))
                          (done)))))))

(deftest fetch-graph-aes-key-for-download-rethrows-without-user-id-test
  (async done
         (let [clear-user-rsa-cache-calls* (atom 0)]
           (-> (p/with-redefs [sync-crypt/e2ee-base (fn [] "https://sync.example.test")
                               sync-crypt/get-user-uuid (fn [] nil)
                               sync-crypt/<clear-item! (fn [_] (p/resolved nil))
                               sync-crypt/<set-item! (fn [_ _] (p/resolved nil))
                               sync-crypt/<clear-user-rsa-key-pair-cache! (fn [_base _user-id]
                                                                            (swap! clear-user-rsa-cache-calls* inc)
                                                                            (p/resolved nil))
                               sync-crypt/<get-user-rsa-key-pair-raw (fn [_base]
                                                                       (p/resolved {:public-key "pk-old"
                                                                                    :encrypted-private-key "enc-old"}))
                               sync-crypt/<decrypt-private-key (fn [_] (p/resolved :private-key-old))
                               sync-crypt/<fetch-graph-encrypted-aes-key-raw (fn [_base _graph-id]
                                                                               (p/resolved {:encrypted-aes-key
                                                                                            (ldb/write-transit-str "encrypted-aes")}))
                               crypt/<decrypt-aes-key (fn [_ _]
                                                        (p/rejected (ex-info "decrypt-aes-key" {})))]
                 (sync-crypt/<fetch-graph-aes-key-for-download "graph-1"))
               (p/then (fn [_]
                         (is false "expected decrypt-aes-key failure")
                         (done)))
               (p/catch (fn [e]
                          (is (= "decrypt-aes-key" (ex-message e)))
                          (is (zero? @clear-user-rsa-cache-calls*))
                          (done)))))))

(deftest user-rsa-key-pair-cache-is-scoped-by-server-test
  (async done
         (let [kv-store (atom {})
               platform-map {:env {:runtime :node :owner-source :electron}}]
           (-> (p/with-redefs [platform/current (fn [] platform-map)
                               platform/kv-get (fn [_ k] (p/resolved (get @kv-store k)))
                               platform/kv-set! (fn [_ k v]
                                                  (if (nil? v)
                                                    (swap! kv-store dissoc k)
                                                    (swap! kv-store assoc k v))
                                                  (p/resolved nil))]
                 (p/let [pair-a {:public-key "pk-a" :encrypted-private-key "enc-a"}
                         pair-b {:public-key "pk-b" :encrypted-private-key "enc-b"}
                         _ (#'sync-crypt/<set-user-rsa-key-pair-to-idb! "https://server-a.example" "user-1" pair-a)
                         _ (#'sync-crypt/<set-user-rsa-key-pair-to-idb! "https://server-b.example" "user-1" pair-b)
                         cached-a (#'sync-crypt/<get-user-rsa-key-pair-from-idb "https://server-a.example" "user-1")
                         cached-b (#'sync-crypt/<get-user-rsa-key-pair-from-idb "https://server-b.example" "user-1")
                         cached-c (#'sync-crypt/<get-user-rsa-key-pair-from-idb "https://server-c.example" "user-1")]
                   (is (= "pk-a" (:public-key cached-a)) "returns server-a's key for server-a")
                   (is (= "pk-b" (:public-key cached-b)) "returns server-b's key for server-b")
                   (is (nil? cached-c) "cache miss for unknown server")
                   (p/let [_ (#'sync-crypt/<clear-user-rsa-key-pair-cache! "https://server-a.example" "user-1")
                           cleared (#'sync-crypt/<get-user-rsa-key-pair-from-idb "https://server-a.example" "user-1")
                           intact (#'sync-crypt/<get-user-rsa-key-pair-from-idb "https://server-b.example" "user-1")]
                     (is (nil? cleared) "server-a cleared")
                     (is (= "pk-b" (:public-key intact)) "server-b untouched"))))
               (p/catch (fn [e] (is false (str e))))
               (p/finally (fn [] (done)))))))

(deftest decrypt-text-value-legacy-plaintext-test
  (async done
         (-> (p/let [aes-key (crypt/<generate-aes-key)
                     plaintext "$$$favorites"
                     encrypted (crypt/<encrypt-uint8array aes-key (.encode (js/TextEncoder.) plaintext))
                     encrypted-str (ldb/write-transit-str encrypted)
                     decrypted (sync-crypt/<decrypt-text-value aes-key encrypted-str)]
               (is (= plaintext decrypted))
               (done))
             (p/catch (fn [e]
                        (is false (str e))
                        (done))))))

(deftest semantic-ciphertext-decrypts-after-download-for-each-graph-member-test
  (async done
         (-> (p/let [aes-key (crypt/<generate-aes-key)
                     exported-key (crypt/<export-aes-key aes-key)
                     key-base64 (js/btoa (.join (js/Array.from exported-key #(js/String.fromCharCode %)) ""))
                     request (js/Request. "https://sync.example.test/api/v1/graphs/graph-1/e2ee/encrypt"
                                          #js {:method "POST"
                                               :headers #js {"content-type" "application/json"}
                                               :body (js/JSON.stringify #js {:key key-base64
                                                                             :texts #js ["Shared 名称" "shared 名称"]})})
                     response (e2ee-handler/handle {:request request :env #js {}
                                                    :graph-id "graph-1" :handler :semantic/e2ee-encrypt})
                     body (.json response)
                     texts (aget body "texts")]
               (is (= 200 (.-status response)))
               (p/loop [members ["original-member" "later-member"]]
                 (when-let [member (first members)]
                   (p/let [pair (crypt/<generate-rsa-key-pair)
                           wrapped (crypt/<encrypt-aes-key (:publicKey pair) aes-key)
                           downloaded-key
                           (p/with-redefs [sync-crypt/e2ee-base (constantly "https://sync.example.test")
                                           sync-crypt/<clear-item! (fn [_] (p/resolved nil))
                                           sync-crypt/<set-item! (fn [_ _] (p/resolved nil))
                                           sync-crypt/<get-user-rsa-key-pair-raw
                                           (fn [_] (p/resolved {:public-key "synthetic-public-key"
                                                                :encrypted-private-key "synthetic-encrypted-private-key"}))
                                           sync-crypt/<decrypt-private-key (fn [_] (p/resolved (:privateKey pair)))
                                           sync-crypt/<fetch-graph-encrypted-aes-key-raw
                                           (fn [_ _] (p/resolved {:encrypted-aes-key (ldb/write-transit-str wrapped)}))]
                             (sync-crypt/<fetch-graph-aes-key-for-download (str (random-uuid))))
                           decrypted (decrypt-snapshot-datoms-batch-orig
                                      downloaded-key
                                      [{:a :block/title :v (aget texts 0)}
                                       {:a :block/name :v (aget texts 1)}])]
                     (is (= ["Shared 名称" "shared 名称"] (mapv :v decrypted)) member)
                     (p/recur (next members))))))
             (p/catch #(is false (str %)))
             (p/finally done))))
