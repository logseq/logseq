(ns logseq.db-sync.worker-auth-test
  (:require [cljs.test :refer [async deftest is]]
            [logseq.common.authorization :as authorization]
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

(deftest verified-id-token-claims-require-verification-with-fallback-enabled-test
  (async done
         (let [token "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJ1MSIsImF1ZCI6ImRlc2t0b3AtY2xpZW50IiwidG9rZW5fdXNlIjoiaWQifQ.signature"
               request (js/Request. "http://localhost/api/v1/personal-access-tokens"
                                    #js {:headers #js {"authorization" (str "Bearer " token)}})
               env #js {"COGNITO_CLIENT_ID" "desktop-client"
                        "DB_SYNC_ALLOW_UNVERIFIED_JWT_CLAIMS" "true"}]
           (-> (p/with-redefs [authorization/verify-jwt
                               (fn [_token _env] (p/rejected (ex-info "jwks" {})))]
                 (-> (auth/<verified-id-token-claims request env)
                     (p/then (fn [_] (is false "expected verification failure")))
                     (p/catch (fn [error] (is (= "jwks" (ex-message error)))))))
               (p/then (fn [] (done)))))))

(deftest verified-id-token-claims-reject-secondary-client-test
  (async done
         (let [request (js/Request. "http://localhost/api/v1/personal-access-tokens"
                                    #js {:headers #js {"authorization" "Bearer other-client-id-token"}})
               env #js {"COGNITO_CLIENT_ID" "desktop-client"
                        "COGNITO_CLIENT_IDS" "other-client"}]
           (-> (p/with-redefs [authorization/verify-jwt
                               (fn [_token _env]
                                 (p/resolved #js {"sub" "owner"
                                                  "aud" "other-client"
                                                  "token_use" "id"}))]
                 (p/let [claims (auth/<verified-id-token-claims request env)]
                   (is (nil? claims))))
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

(deftest third-party-oauth-token-predicate-test
  (let [env #js {"COGNITO_CLIENT_ID" "app-client"
                 "COGNITO_CLIENT_IDS" "chatgpt-client, other-client"}]
    ;; a token carrying a logseq/* scope
    (is (true? (auth/third-party-oauth-token? #js {"sub" "u1" "scope" "logseq/read"} env)))
    (is (true? (auth/third-party-oauth-token? #js {"sub" "u1" "scope" "openid logseq/write"} env)))
    ;; a token issued to an additional (third-party) client id
    (is (true? (auth/third-party-oauth-token? #js {"sub" "u1" "client_id" "chatgpt-client"} env)))
    (is (true? (auth/third-party-oauth-token? #js {"sub" "u1" "aud" "other-client"} env)))
    ;; the app's own client and unscoped tokens stay on the native surface
    (is (false? (auth/third-party-oauth-token? #js {"sub" "u1" "client_id" "app-client"} env)))
    (is (false? (auth/third-party-oauth-token? #js {"sub" "u1" "scope" "openid profile"} env)))
    (is (false? (auth/third-party-oauth-token? #js {"sub" "u1"} env)))
    (is (false? (auth/third-party-oauth-token? nil env)))
    ;; the primary client id listed again among the additional ids
    (is (false? (auth/third-party-oauth-token?
                 #js {"sub" "u1" "client_id" "app-client"}
                 #js {"COGNITO_CLIENT_ID" "app-client"
                      "COGNITO_CLIENT_IDS" "app-client, chatgpt-client"})))
    ;; PAT claims carry a scope of their own and a pat_id
    (is (false? (auth/third-party-oauth-token?
                 #js {"sub" "u1" "scope" "logseq/read" "pat_id" "pat-1" "pat_graph_id" "graph-1"}
                 env)))))

(deftest auth-claims-falls-back-only-on-jwks-unavailability-test
  (async done
         (let [token "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJ1MSJ9.signature"
               request (js/Request. "http://localhost/graphs"
                                    #js {:headers #js {"authorization" (str "Bearer " token)}})
               env #js {"DB_SYNC_ALLOW_UNVERIFIED_JWT_CLAIMS" "true"}]
           (-> (p/with-redefs [authorization/verify-jwt
                               (fn [_token _env]
                                 ;; a fetch TypeError, not the "jwks" ex-info
                                 (p/rejected (js/Error. "Failed to parse URL")))]
                 (p/let [claims (auth/auth-claims request env)]
                   (is (nil? claims))
                   (is (= "u1" (aget (auth/unsafe-jwt-claims token) "sub")))))
               (p/then (fn [] (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))
