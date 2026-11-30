(ns logseq.db-sync.worker-auth-test
  (:require [cljs.test :refer [async deftest is]]
            [logseq.common.authorization :as authorization]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.index :as index]
            [logseq.db-sync.worker.auth :as auth]
            [promesa.core :as p]))

(deftest cognito-client-id-allowlist-test
  (let [env #js {"COGNITO_CLIENT_ID" "web-client"
                 "COGNITO_CLIENT_IDS" "chatgpt-client, admin-client"}]
    (is (authorization/client-id-allowed? env "web-client"))
    (is (authorization/client-id-allowed? env "chatgpt-client"))
    (is (authorization/client-id-allowed? env "admin-client"))
    (is (not (authorization/client-id-allowed? env "unknown-client")))))

(deftest cognito-client-id-allowlist-fails-closed-test
  (is (not (authorization/client-id-allowed? #js {} nil)))
  (is (not (authorization/client-id-allowed? #js {} "")))
  (is (not (authorization/client-id-allowed? #js {"COGNITO_CLIENT_ID" ""} "")))
  (is (not (authorization/client-id-allowed? #js {"COGNITO_CLIENT_IDS" " , "} "chatgpt-client")))
  (is (not (authorization/client-id-allowed? #js {"COGNITO_CLIENT_ID" "web-client"} nil))))

(deftest auth-claims-uses-jwt-verification-test
  (async done
         (let [request (js/Request. "http://localhost/graphs"
                                    #js {:headers #js {"authorization" "Bearer dev-token"}})]
           (-> (p/with-redefs [authorization/verify-jwt
                               (fn [token _env]
                                 (js/Promise.resolve #js {"sub" (str "jwt:" token)}))]
                 (p/let [claims (auth/auth-claims request #js {})]
                   (is (= "jwt:dev-token" (aget claims "sub")))))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest auth-claims-without-token-returns-nil-test
  (async done
         (let [request (js/Request. "http://localhost/graphs")]
           (-> (p/let [claims (auth/auth-claims request #js {})]
                 (is (nil? claims)))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest auth-claims-expired-token-returns-nil-test
  (async done
         (let [request (js/Request. "http://localhost/graphs"
                                    #js {:headers #js {"authorization" "Bearer expired-token"}})]
           (-> (p/with-redefs [authorization/verify-jwt
                               (fn [_token _env]
                                 (p/rejected (ex-info "exp" {})))]
                 (p/let [claims (auth/auth-claims request #js {})]
                   (is (nil? claims))))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest auth-claims-jwks-error-propagates-test
  (async done
         (let [request (js/Request. "http://localhost/graphs"
                                    #js {:headers #js {"authorization" "Bearer broken-token"}})]
           (-> (p/with-redefs [authorization/verify-jwt
                               (fn [_token _env]
                                 (p/rejected (ex-info "jwks" {})))]
                 (auth/auth-claims request #js {}))
               (p/then (fn [_]
                         (is false "expected rejection when jwks fetch fails")
                         (done)))
               (p/catch (fn [error]
                          (is (= "jwks" (ex-message error)))
                          (done)))))))

(deftest auth-claims-jwks-error-falls-back-to-unsafe-claims-when-enabled-test
  (async done
         (let [token "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJ1MSJ9.signature"
               request (js/Request. "http://localhost/graphs"
                                   #js {:headers #js {"authorization" (str "Bearer " token)}})
               env #js {"DB_SYNC_ALLOW_UNVERIFIED_JWT_CLAIMS" "true"}]
           (-> (p/with-redefs [authorization/verify-jwt
                               (fn [_token _env]
                                 (p/rejected (ex-info "jwks" {})))]
                 (p/let [claims (auth/auth-claims request env)]
                   (is (= "u1" (aget claims "sub")))))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest auth-claims-expired-jwt-short-circuits-verification-test
  (async done
         (let [expired-token "eyJhbGciOiJSUzI1NiJ9.eyJleHAiOjEsInN1YiI6InUxIn0.signature"
               request (js/Request. "http://localhost/graphs"
                                    #js {:headers #js {"authorization" (str "Bearer " expired-token)}})
               verify-called? (atom false)]
           (-> (p/with-redefs [authorization/verify-jwt
                               (fn [_token _env]
                                 (reset! verify-called? true)
                                 (p/rejected (ex-info "should-not-be-called" {})))]
                 (p/let [claims (auth/auth-claims request #js {})]
                   (is (nil? claims))
                   (is (false? @verify-called?))))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(defn- bearer-request [path token]
  (js/Request. (str "http://localhost" path)
               #js {:headers #js {"authorization" (str "Bearer " token)}}))

(defn- <claims-for-token [token _env]
  (js/Promise.resolve #js {"sub" token}))

(defn- <claims-sub
  [f request env]
  (p/let [claims (f request env)]
    (some-> claims (aget "sub"))))

(deftest auth-claims-without-allowlist-is-unchanged-test
  (async done
         (-> (p/with-redefs [authorization/verify-jwt <claims-for-token]
               (p/let [unset (<claims-sub auth/auth-claims (bearer-request "/graphs" "user-a") #js {})]
                 (is (= "user-a" unset))))
             (p/then (fn [] (done)))
             (p/catch (fn [error]
                        (is false (str error))
                        (done))))))

(deftest auth-claims-allowlist-without-ids-fails-closed-test
  (async done
         (-> (p/with-redefs [authorization/verify-jwt <claims-for-token]
               (p/let [blank (<claims-sub auth/auth-claims (bearer-request "/graphs" "user-a")
                                          #js {"DB_SYNC_ALLOWED_USER_IDS" ""})
                       separators (<claims-sub auth/auth-claims (bearer-request "/graphs" "user-a")
                                               #js {"DB_SYNC_ALLOWED_USER_IDS" " , "})
                       semantic (<claims-sub auth/semantic-auth-claims (bearer-request "/graphs" "user-a")
                                             #js {"DB_SYNC_ALLOWED_USER_IDS" " , "})]
                 (is (nil? blank))
                 (is (nil? separators))
                 (is (nil? semantic))))
             (p/then (fn [] (done)))
             (p/catch (fn [error]
                        (is false (str error))
                        (done))))))

(deftest auth-claims-owner-allowlist-test
  (async done
         (let [env #js {"DB_SYNC_ALLOWED_USER_IDS" "user-a, user-b  user-c"}]
           (-> (p/with-redefs [authorization/verify-jwt <claims-for-token]
                 (p/let [a (<claims-sub auth/auth-claims (bearer-request "/graphs" "user-a") env)
                         c (<claims-sub auth/auth-claims (bearer-request "/graphs" "user-c") env)
                         other (<claims-sub auth/auth-claims (bearer-request "/graphs" "user-x") env)
                         no-token (<claims-sub auth/auth-claims (js/Request. "http://localhost/graphs") env)]
                   (is (= "user-a" a))
                   (is (= "user-c" c))
                   (is (nil? other))
                   (is (nil? no-token))))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest auth-claims-allowlist-does-not-swallow-verification-errors-test
  (async done
         (-> (p/with-redefs [authorization/verify-jwt
                             (fn [_ _] (p/rejected (ex-info "jwks" {})))]
               (p/let [result (-> (auth/auth-claims (bearer-request "/graphs" "user-a")
                                                    #js {"DB_SYNC_ALLOWED_USER_IDS" "user-a"})
                                  (p/then (fn [_] :resolved))
                                  (p/catch (fn [error] (ex-message error))))]
                 (is (= "jwks" result))))
             (p/then (fn [] (done)))
             (p/catch (fn [error]
                        (is false (str error))
                        (done))))))

(deftest allowlisted-user-test
  (is (false? (auth/allowlisted-user? #js {} "user-a")))
  (is (false? (auth/allowlisted-user? #js {"DB_SYNC_ALLOWED_USER_IDS" ""} "user-a")))
  (is (false? (auth/allowlisted-user? #js {"DB_SYNC_ALLOWED_USER_IDS" " , "} "user-a")))
  (is (true? (auth/allowlisted-user? #js {"DB_SYNC_ALLOWED_USER_IDS" "user-a,user-b"} "user-b")))
  (is (false? (auth/allowlisted-user? #js {"DB_SYNC_ALLOWED_USER_IDS" "user-a"} "user-b")))
  (is (false? (auth/allowlisted-user? #js {"DB_SYNC_ALLOWED_USER_IDS" "user-a"} nil))))

(defn- pat-env [allowed]
  (let [env #js {"DB" #js {}}]
    (when allowed
      (aset env "DB_SYNC_ALLOWED_USER_IDS" allowed))
    env))

(defn- <semantic-pat-sub
  [env]
  (let [request (bearer-request "/semantic/pages" "logseq_pat_abc")]
    (p/with-redefs [index/<personal-access-token-by-hash
                    (fn [_ _]
                      (p/resolved {:id "pat-1"
                                   :user-id "user-a"
                                   :graph-id "graph-1"
                                   :permission "both"
                                   :expires-at (+ (common/now-ms) 100000)}))]
      (<claims-sub auth/semantic-auth-claims request env))))

(deftest semantic-auth-claims-pat-owner-allowlist-test
  (async done
         (-> (p/let [unset (<semantic-pat-sub (pat-env nil))
                     allowed (<semantic-pat-sub (pat-env "user-a"))
                     other (<semantic-pat-sub (pat-env "user-b"))]
               (is (= "user-a" unset))
               (is (= "user-a" allowed))
               (is (nil? other)))
             (p/then (fn [] (done)))
             (p/catch (fn [error]
                        (is false (str error))
                        (done))))))

(deftest semantic-auth-claims-jwt-owner-allowlist-test
  (async done
         (let [env #js {"DB_SYNC_ALLOWED_USER_IDS" "user-a"}]
           (-> (p/with-redefs [authorization/verify-jwt <claims-for-token]
                 (p/let [a (<claims-sub auth/semantic-auth-claims (bearer-request "/semantic/pages" "user-a") env)
                         x (<claims-sub auth/semantic-auth-claims (bearer-request "/semantic/pages" "user-x") env)]
                   (is (= "user-a" a))
                   (is (nil? x))))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))
