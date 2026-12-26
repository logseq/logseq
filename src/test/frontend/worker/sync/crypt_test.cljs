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
            [lambdaisland.glogi :as log]
            [logseq.common.util :as common-util]
            [logseq.db :as ldb]
            [promesa.core :as p]))

(def ^:private decrypt-snapshot-datoms-batch-orig sync-crypt/<decrypt-snapshot-datoms-batch)

(defn- <encrypt-text-for-snapshot
  [aes-key value]
  (p/let [encrypted (crypt/<encrypt-text aes-key (ldb/write-transit-str value))]
    (ldb/write-transit-str encrypted)))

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

(deftest save-e2ee-password-uses-secret-storage-in-electron-runtime-test
  (async done
         (let [platform-map {:env {:runtime :node
                                   :owner-source :electron}}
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
                         (is (= "logseq-encrypted-password" (:key (first @secret-calls))))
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

(def ^:private pending-graph-created-at 1000000)

(defn- pending-graph
  "The pending record `upload-graph!` passes for `graph-id`, created now and bound
  to user-1"
  [graph-id]
  {:graph-id graph-id
   :user-id "user-1"
   :added-at pending-graph-created-at
   :window-ms 30000})

(defn- <ensure-graph-aes-key-against-server!
  "Runs `<ensure-graph-aes-key` for the e2ee graph `graph-id` with no cached key, as
  `user` (the token's sub, from `*user`), against a server whose answers come from
  `(respond method path n)` for the n-th request to `method path`: `[status body]`,
  or nil for the default (the user's keys, no aes-key for the graph yet, and the
  key upload accepted). The clock (`common-util/time-ms`) starts at
  `pending-graph-created-at`, each request takes 100 ms, and a retry delay moves
  the clock instead of sleeping. `(during-delay n delay-ms)`, when given, runs
  while the n-th retry delay waits and gives how many ms late its timer fires, or
  nil for on time. Resolves to the result or error, the requests, the retry
  delays, the elapsed time and the log messages."
  [{:keys [graph-id *user pending-remote-graph respond during-delay]}]
  (let [fetch-prev js/fetch
        state-prev @worker-state/*state
        *now (atom pending-graph-created-at)
        *requests (atom [])
        *delays (atom [])
        *logs (atom [])
        aes-key-path (str "/e2ee/graphs/" graph-id "/aes-key")
        default-response (fn [method path]
                           (cond
                             (= ["GET" "/e2ee/user-keys"] [method path])
                             [200 "{\"public-key\":\"public-key\",\"encrypted-private-key\":\"encrypted-private-key\"}"]

                             (= ["GET" aes-key-path] [method path])
                             [200 "{\"encrypted-aes-key\":null}"]

                             (= ["POST" aes-key-path] [method path])
                             [200 "{\"encrypted-aes-key\":\"encrypted-aes-key\"}"]

                             :else
                             [404 "{\"error\":\"not found\"}"]))]
    (reset! worker-state/*state (assoc state-prev :auth/id-token "token"))
    (set! js/fetch
          (fn [url ^js opts]
            (let [method (.-method opts)
                  path (string/replace url "https://example.com" "")
                  n (inc (count (filter #{[method path]} @*requests)))
                  [status body] (or (respond method path n)
                                    (default-response method path))]
              (swap! *requests conj [method path])
              (swap! *now + 100)
              (js/Promise.resolve
               #js {:ok (< status 300)
                    :status status
                    :text (fn [] (js/Promise.resolve body))}))))
    (-> (p/with-redefs [sync-crypt/graph-e2ee? (fn [_repo] true)
                        sync-crypt/e2ee-base (fn [] "https://example.com")
                        worker-state/get-id-token (fn [] "token")
                        worker-util/parse-jwt (fn [_] {:sub @*user})
                        sync-crypt/<decrypt-private-key (fn [_] (p/resolved :private-key))
                        crypt/<import-public-key (fn [_] (p/resolved :public-key))
                        crypt/<generate-aes-key (fn [] (p/resolved :generated-aes-key))
                        crypt/<encrypt-aes-key (fn [_public-key _aes-key] (p/resolved :encrypted))
                        ldb/write-transit-str (fn [_] "encrypted-aes-key")
                        ldb/read-transit-str (fn [value] value)
                        platform/current (fn [] {:runtime :test})
                        platform/kv-get (fn [_platform _k] (p/resolved nil))
                        platform/kv-set! (fn [_platform _k _value] (p/resolved nil))
                        common-util/time-ms (fn [] @*now)
                        sync-crypt/<pending-graph-aes-key-retry-delay (fn [delay-ms]
                                                                         (swap! *delays conj delay-ms)
                                                                         (let [late-ms (when during-delay
                                                                                         (during-delay (count @*delays) delay-ms))]
                                                                           (swap! *now + delay-ms (or late-ms 0)))
                                                                         (p/resolved nil))
                        log/log (fn
                                  ([_name level message] (swap! *logs conj [level message]))
                                  ([_name level message _exception] (swap! *logs conj [level message])))]
          (-> (sync-crypt/<ensure-graph-aes-key "repo-1" graph-id pending-remote-graph)
              (p/then (fn [result] {:result result}))
              (p/catch (fn [error] {:error error}))))
        (p/then (fn [outcome]
                  (assoc outcome
                         :requests @*requests
                         :aes-key-gets (count (filter #{["GET" aes-key-path]} @*requests))
                         :delays @*delays
                         :elapsed-ms (- @*now pending-graph-created-at)
                         :logs @*logs)))
        (p/finally (fn []
                     (set! js/fetch fetch-prev)
                     (reset! worker-state/*state state-prev))))))

(defn- logged
  [logs k]
  (keep (fn [[level message]] (when-let [data (get message k)] [level data])) logs))

(def ^:private forbidden [403 "{\"error\":\"forbidden\"}"])

(defn- <run-cases
  "Runs `(<f case)` for each case one after another (the runs share `js/fetch` and
  redefs), resolving to `[case outcome]` pairs"
  [cases <f]
  (reduce (fn [acc case']
            (p/let [outcomes acc
                    outcome (<f case')]
              (conj outcomes [case' outcome])))
          (p/resolved [])
          cases))

(defn- aes-key-get-403s
  "Answers the first `n` GET aes-key requests for `graph-id` with 403"
  [graph-id n]
  (fn [method path i]
    (when (and (= ["GET" (str "/e2ee/graphs/" graph-id "/aes-key")] [method path])
               (<= i n))
      forbidden)))

(defn- not-retried?
  "The outcome of a request that failed with the server's error, as it did before
  the pending retry: one GET aes-key at most, no retry delay, no retry log"
  [{:keys [error aes-key-gets delays logs]} status]
  (and (= "db-sync request failed" (ex-message error))
       (= status (:status (ex-data error)))
       (nil? (:code (ex-data error)))
       (<= aes-key-gets 1)
       (empty? delays)
       (empty? (logged logs :db-sync/retry-pending-graph-aes-key))
       (empty? (logged logs :db-sync/give-up-pending-graph-aes-key))))

(deftest pending-graph-aes-key-403-is-retried-until-it-succeeds-test
  (async done
         (let [graph-id (str (random-uuid))]
           (-> (<ensure-graph-aes-key-against-server!
                {:graph-id graph-id
                 :*user (atom "user-1")
                 :pending-remote-graph (pending-graph graph-id)
                 :respond (aes-key-get-403s graph-id 2)})
               (p/then (fn [{:keys [result error requests aes-key-gets delays logs]}]
                         (is (nil? error) (str error))
                         (is (= :generated-aes-key result)
                             "the graph gets its aes-key once the server lets the creator read it")
                         (is (= 3 aes-key-gets) "two 403s, then the GET succeeds")
                         (is (= ["POST" (str "/e2ee/graphs/" graph-id "/aes-key")] (last requests))
                             "the new key is uploaded as before")
                         (is (= [250 500] delays) "the delay doubles")
                         (is (= [[:info {:graph-id graph-id :attempt 1 :elapsed-ms 200 :retry-in-ms 250}]
                                 [:info {:graph-id graph-id :attempt 2 :elapsed-ms 550 :retry-in-ms 500}]]
                                (logged logs :db-sync/retry-pending-graph-aes-key)))
                         (is (empty? (logged logs :db-sync/give-up-pending-graph-aes-key)))))
               (p/finally done)))))

(deftest pending-graph-aes-key-403-gives-up-at-the-end-of-the-pending-window-test
  (async done
         (let [graph-id (str (random-uuid))]
           (-> (<ensure-graph-aes-key-against-server!
                {:graph-id graph-id
                 :*user (atom "user-1")
                 :pending-remote-graph (pending-graph graph-id)
                 :respond (aes-key-get-403s graph-id 1000)})
               (p/then (fn [{:keys [result error requests aes-key-gets delays elapsed-ms logs]}]
                         (is (nil? result))
                         (is (= "graph aes-key still forbidden after create" (ex-message error)))
                         (is (= {:code :db-sync/pending-graph-aes-key-forbidden
                                 :graph-id graph-id
                                 :attempts 11
                                 :elapsed-ms 28950
                                 :status 403
                                 :url (str "https://example.com/e2ee/graphs/" graph-id "/aes-key")}
                                (ex-data error))
                             "the error the app surfaces as the upload failing")
                         (is (= 403 (:status (ex-data (ex-cause error)))) "the server's last 403 is the cause")
                         (is (= [250 500 1000 2000 4000 4000 4000 4000 4000 4000] delays)
                             "the delay doubles up to 4 s")
                         (is (= 11 aes-key-gets))
                         (is (< 25000 elapsed-ms 30000) "gives up within the 30 s pending window")
                         (is (not-any? #{["POST" (str "/e2ee/graphs/" graph-id "/aes-key")]} requests)
                             "no key is uploaded")
                         (is (= [[:error {:graph-id graph-id :attempts 11 :elapsed-ms 28950 :window-ms 30000}]]
                                (logged logs :db-sync/give-up-pending-graph-aes-key)))
                         (is (= 10 (count (logged logs :db-sync/retry-pending-graph-aes-key))))))
               (p/finally done)))))

(deftest aes-key-403-for-a-graph-that-is-not-pending-fails-at-once-test
  (async done
         (let [graph-id (str (random-uuid))
               cases {:no-pending-graph nil
                      :another-graph-pending (pending-graph (str (random-uuid)))
                      :pending-window-over (assoc (pending-graph graph-id)
                                                  :added-at (- pending-graph-created-at 31000))}]
           (-> (<run-cases cases
                            (fn [[_case-name pending]]
                              (<ensure-graph-aes-key-against-server!
                               {:graph-id graph-id
                                :*user (atom "user-1")
                                :pending-remote-graph pending
                                :respond (aes-key-get-403s graph-id 1000)})))
               (p/then (fn [outcomes]
                         (doseq [[[case-name] outcome] outcomes]
                           (is (not-retried? outcome 403) (str case-name))
                           (is (= 1 (:aes-key-gets outcome)) (str case-name)))))
               (p/finally done)))))

(deftest pending-graph-aes-key-error-other-than-403-fails-at-once-test
  (async done
         (let [graph-id (str (random-uuid))]
           (-> (<run-cases [401 404 500 503]
                            (fn [status]
                              (<ensure-graph-aes-key-against-server!
                               {:graph-id graph-id
                                :*user (atom "user-1")
                                :pending-remote-graph (pending-graph graph-id)
                                :respond (fn [method path _n]
                                           (when (= ["GET" (str "/e2ee/graphs/" graph-id "/aes-key")]
                                                    [method path])
                                             [status "{\"error\":\"failed\"}"]))})))
               (p/then (fn [outcomes]
                         (doseq [[status outcome] outcomes]
                           (is (not-retried? outcome status) (str status))
                           (is (= 1 (:aes-key-gets outcome)) (str status)))))
               (p/finally done)))))

(deftest pending-graph-403-on-another-endpoint-fails-at-once-test
  (async done
         (let [graph-id (str (random-uuid))
               aes-key-path (str "/e2ee/graphs/" graph-id "/aes-key")
               cases {;; the key upload that follows the GET
                      ["POST" aes-key-path] 1
                      ;; the user's keys, fetched before the GET
                      ["GET" "/e2ee/user-keys"] 0}]
           (-> (<run-cases cases
                            (fn [[endpoint _aes-key-gets]]
                              (<ensure-graph-aes-key-against-server!
                               {:graph-id graph-id
                                :*user (atom "user-1")
                                :pending-remote-graph (pending-graph graph-id)
                                :respond (fn [method path _n]
                                           (when (= endpoint [method path])
                                             forbidden))})))
               (p/then (fn [outcomes]
                         (doseq [[[endpoint aes-key-gets] outcome] outcomes]
                           (is (not-retried? outcome 403) (str endpoint))
                           (is (= aes-key-gets (:aes-key-gets outcome)) (str endpoint))
                           (is (string/ends-with? (:url (ex-data (:error outcome))) (second endpoint))
                               (str endpoint)))))
               (p/finally done)))))

(deftest pending-graph-of-another-user-is-not-retried-test
  (async done
         (let [graph-id (str (random-uuid))]
           (-> (<run-cases {;; user-2 is logged in, the pending graph is user-1's
                             :another-user (pending-graph graph-id)
                             ;; the app had no user when the upload started
                             :pending-without-user (assoc (pending-graph graph-id) :user-id nil)}
                            (fn [[_case-name pending]]
                              (<ensure-graph-aes-key-against-server!
                               {:graph-id graph-id
                                :*user (atom (if (:user-id pending) "user-2" "user-1"))
                                :pending-remote-graph pending
                                :respond (aes-key-get-403s graph-id 1000)})))
               (p/then (fn [outcomes]
                         (doseq [[[case-name] outcome] outcomes]
                           (is (not-retried? outcome 403) (str case-name))
                           (is (= 1 (:aes-key-gets outcome)) (str case-name)))))
               (p/finally done)))))

(deftest pending-graph-aes-key-retry-stops-when-the-user-changes-test
  (async done
         (let [graph-id (str (random-uuid))
               *user (atom "user-1")]
           (-> (<ensure-graph-aes-key-against-server!
                {:graph-id graph-id
                 :*user *user
                 :pending-remote-graph (pending-graph graph-id)
                 :respond (fn [method path n]
                            (when (= ["GET" (str "/e2ee/graphs/" graph-id "/aes-key")] [method path])
                              ;; user-2 logs in while the second GET is in flight
                              (when (= 2 n) (reset! *user "user-2"))
                              forbidden))})
               (p/then (fn [{:keys [error aes-key-gets delays logs]}]
                         (is (= "db-sync request failed" (ex-message error)))
                         (is (= 403 (:status (ex-data error))))
                         (is (nil? (:code (ex-data error))) "the 403 isn't user-2's upload failing")
                         (is (= 2 aes-key-gets))
                         (is (= [250] delays))
                         (is (= [[:warn {:graph-id graph-id :attempts 2 :elapsed-ms 550 :reason :user-changed}]]
                                (logged logs :db-sync/stop-pending-graph-aes-key-retry)))
                         (is (empty? (logged logs :db-sync/give-up-pending-graph-aes-key)))))
               (p/finally done)))))

(defn- <change-user-during-second-retry-delay!
  "Runs the pending graph's aes-key fetch against a server that keeps answering
  403, with the logged-in user becoming `user-after` while the second retry delay
  waits"
  [graph-id user-after]
  (let [*user (atom "user-1")]
    (<ensure-graph-aes-key-against-server!
     {:graph-id graph-id
      :*user *user
      :pending-remote-graph (pending-graph graph-id)
      :respond (aes-key-get-403s graph-id 1000)
      :during-delay (fn [n _delay-ms]
                      (when (= 2 n) (reset! *user user-after))
                      nil)})))

(defn- assert-stopped-quietly-before-the-third-get
  "The fetch sent nothing after the second retry delay and failed with the
  server's 403, which the app doesn't show, logging why it stopped"
  [{:keys [error requests aes-key-gets delays logs]} graph-id reason]
  (is (= 2 aes-key-gets) "no GET after the delay")
  (is (= 3 (count requests)) "no request at all after the delay: the user's keys and two GETs")
  (is (= [250 500] delays))
  (is (= "db-sync request failed" (ex-message error)))
  (is (= 403 (:status (ex-data error))))
  (is (nil? (:code (ex-data error))) "not the give-up the app shows")
  (is (= [[:warn {:graph-id graph-id :attempts 2 :elapsed-ms 1050 :reason reason}]]
         (logged logs :db-sync/stop-pending-graph-aes-key-retry)))
  (is (empty? (logged logs :db-sync/give-up-pending-graph-aes-key))))

(deftest pending-graph-aes-key-retry-sends-nothing-after-a-logout-during-its-delay-test
  (async done
         (let [graph-id (str (random-uuid))]
           (-> (<change-user-during-second-retry-delay! graph-id nil)
               (p/then #(assert-stopped-quietly-before-the-third-get % graph-id :logged-out))
               (p/finally done)))))

(deftest pending-graph-aes-key-retry-sends-nothing-after-an-account-switch-during-its-delay-test
  (async done
         (let [graph-id (str (random-uuid))]
           (-> (<change-user-during-second-retry-delay! graph-id "user-2")
               (p/then #(assert-stopped-quietly-before-the-third-get % graph-id :user-changed))
               (p/finally done)))))

(deftest pending-graph-aes-key-retry-whose-timer-fires-after-the-window-gives-up-without-a-request-test
  (async done
         (let [graph-id (str (random-uuid))]
           (-> (<ensure-graph-aes-key-against-server!
                {:graph-id graph-id
                 :*user (atom "user-1")
                 :pending-remote-graph (pending-graph graph-id)
                 :respond (aes-key-get-403s graph-id 1000)
                 ;; The 10th delay, 4 s from 24.85 s, fires 2.15 s late: at 31 s
                 :during-delay (fn [n _delay-ms] (when (= 10 n) 2150))})
               (p/then (fn [{:keys [error requests aes-key-gets delays elapsed-ms logs]}]
                         (is (= 10 aes-key-gets) "no GET after the window")
                         (is (= 11 (count requests)) "the user's keys and ten GETs")
                         (is (= [250 500 1000 2000 4000 4000 4000 4000 4000 4000] delays))
                         (is (= 31000 elapsed-ms))
                         (is (= "graph aes-key still forbidden after create" (ex-message error)))
                         (is (= {:code :db-sync/pending-graph-aes-key-forbidden
                                 :graph-id graph-id
                                 :attempts 10
                                 :elapsed-ms 31000
                                 :status 403
                                 :url (str "https://example.com/e2ee/graphs/" graph-id "/aes-key")}
                                (ex-data error))
                             "the give-up the app surfaces as the upload failing")
                         (is (= 403 (:status (ex-data (ex-cause error)))) "the server's last 403 is the cause")
                         (is (= [[:error {:graph-id graph-id :attempts 10 :elapsed-ms 31000 :window-ms 30000}]]
                                (logged logs :db-sync/give-up-pending-graph-aes-key)))
                         (is (empty? (logged logs :db-sync/stop-pending-graph-aes-key-retry)))))
               (p/finally done)))))
