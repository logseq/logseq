(ns logseq.common.authorization
  "jwt token authorization"
  (:require [clojure.string :as string]
            [promesa.core :as p]))

(def text-decoder (js/TextDecoder.))
(def text-encoder (js/TextEncoder.))

(def ^:private jwks-ttl-ms (* 6 60 60 1000))
;; Cognito overlapping key rotation is measured in hours; this only bounds
;; unverified unknown-kid traffic, not a real rotation window.
(def ^:private jwks-force-refresh-min-interval-ms (* 5 60 1000))
(def ^:private jwks-fetch-timeout-ms 5000)
(def ^:private token-ttl-ms (* 60 60 1000))

(defonce ^:private *jwks-cache (atom {:url nil :keys nil :fetched-at 0}))
(defonce ^:private *jwks-inflight (atom nil))
(defonce ^:private *token-cache-state
  (atom {:tokens {}
         :expiry-queue cljs.core/PersistentQueue.EMPTY}))

(defn- get-now-ms []
  (.now js/Date))

(defn- cached-token
  [token now-s now-ms]
  (when-let [{:keys [payload exp cached-at]} (get-in @*token-cache-state [:tokens token])]
    (when (and (number? exp)
               (> exp now-s)
               (< (- now-ms cached-at) token-ttl-ms))
      payload)))

(defn- remove-expired-tokens
  [{:keys [tokens expiry-queue]} now-ms]
  (loop [tokens tokens
         expiry-queue expiry-queue]
    (if-let [{:keys [token cached-at]} (peek expiry-queue)]
      (if (>= (- now-ms cached-at) token-ttl-ms)
        (recur (if (= cached-at (get-in tokens [token :cached-at]))
                 (dissoc tokens token)
                 tokens)
               (pop expiry-queue))
        {:tokens tokens :expiry-queue expiry-queue})
      {:tokens tokens :expiry-queue expiry-queue})))

(defn- cache-token!
  [token payload]
  (let [exp (aget payload "exp")]
    (when (number? exp)
      (let [cached-at (get-now-ms)]
        (swap! *token-cache-state
               (fn [cache]
                 (-> (remove-expired-tokens cache cached-at)
                     (assoc-in [:tokens token] {:payload payload
                                                :exp exp
                                                :cached-at cached-at})
                     (update :expiry-queue conj {:token token
                                                 :cached-at cached-at}))))))))

(defn- jwks-fetch-signal []
  (if (and (exists? js/AbortSignal) (fn? (.-timeout js/AbortSignal)))
    (.timeout js/AbortSignal jwks-fetch-timeout-ms)
    (let [controller (js/AbortController.)]
      (js/setTimeout #(.abort controller) jwks-fetch-timeout-ms)
      (.-signal controller))))

(defn- cached-jwks-keys [url now force?]
  (let [cache @*jwks-cache
        cached-url (:url cache)
        jwks-keys (:keys cache)
        fetched-at (:fetched-at cache)
        same-url? (= cached-url url)
        recent-attempt? (and same-url?
                             (pos? fetched-at)
                             (< (- now fetched-at) jwks-force-refresh-min-interval-ms))
        fresh? (and (not force?)
                    same-url?
                    jwks-keys
                    (< (- now fetched-at) jwks-ttl-ms))]
    (cond
      fresh?
      jwks-keys

      (and force? recent-attempt?)
      (or jwks-keys #js [])

      (and (not force?) recent-attempt? (nil? jwks-keys))
      #js []

      :else
      nil)))

(defn- remember-jwks-attempt! [url now jwks-keys]
  (reset! *jwks-cache {:url url :keys jwks-keys :fetched-at now}))

(defn- <fetch-jwks-keys [url now]
  (let [inflight @*jwks-inflight]
    (if (and inflight (= url (:url inflight)))
      (:p inflight)
      (let [p (-> (p/let [jwks-resp (.fetch js/globalThis url #js {:signal (jwks-fetch-signal)})
                          _ (when-not (.-ok jwks-resp) (throw (ex-info "jwks" {})))
                          jwks (.json jwks-resp)
                          jwks-keys (or (aget jwks "keys") #js [])]
                    (remember-jwks-attempt! url now jwks-keys)
                    jwks-keys)
                  (p/catch (fn [error]
                             (swap! *jwks-cache
                                    (fn [cache]
                                      {:url url
                                       :keys (when (= url (:url cache)) (:keys cache))
                                       :fetched-at now}))
                             (p/rejected (if (= "jwks" (ex-message error))
                                           error
                                           (ex-info "jwks" {:cause error})))))
                  (p/finally (fn []
                               (when (= url (:url @*jwks-inflight))
                                 (reset! *jwks-inflight nil)))))]
        (reset! *jwks-inflight {:url url :p p})
        p))))

(defn- get-jwks-keys
  [url & {:keys [force?]}]
  (let [now (get-now-ms)]
    (if-let [jwks-keys (cached-jwks-keys url now force?)]
      (p/resolved jwks-keys)
      (<fetch-jwks-keys url now))))

(defn- base64url->uint8array [input]
  (let [pad (if (pos? (mod (count input) 4))
              (apply str (repeat (- 4 (mod (count input) 4)) "="))
              "")
        base64 (-> (str input pad)
                   (string/replace "-" "+")
                   (string/replace "_" "/"))
        raw (js/atob base64)
        data (js/Uint8Array. (.-length raw))]
    (dotimes [i (.-length raw)]
      (aset data i (.charCodeAt raw i)))
    data))

(defn- decode-jwt-part [part]
  (let [data (base64url->uint8array part)]
    (js/JSON.parse (.decode text-decoder data))))

(defn client-id-allowed? [env client-id]
  (let [primary-client-id (aget env "COGNITO_CLIENT_ID")
        additional-client-ids (->> (string/split (or (aget env "COGNITO_CLIENT_IDS") "") #",")
                                   (map string/trim)
                                   (remove string/blank?))
        allowed-client-ids (cond-> (set additional-client-ids)
                             (and (string? primary-client-id) (not (string/blank? primary-client-id)))
                             (conj primary-client-id))]
    (and (string? client-id)
         (not (string/blank? client-id))
         (contains? allowed-client-ids client-id))))

(defn- import-rsa-key [jwk]
  (.importKey js/crypto.subtle
              "jwk"
              jwk
              #js {:name "RSASSA-PKCS1-v1_5" :hash "SHA-256"}
              false
              #js ["verify"]))

(defn verify-jwt [token env]
  (let [parts (string/split token #"\.")]
    (if (not= 3 (count parts))
      (p/rejected (ex-info "invalid" {}))
      (let [header-part (nth parts 0)
            payload-part (nth parts 1)
            signature-part (nth parts 2)
            now-ms (get-now-ms)
            now-s (js/Math.floor (/ now-ms 1000))]
        (if-let [cached (cached-token token now-s now-ms)]
          (p/resolved cached)
          (p/let [header (decode-jwt-part header-part)
                  payload (decode-jwt-part payload-part)
                  issuer (aget env "COGNITO_ISSUER")
                  client-id-claim (or (aget payload "aud")
                                      (aget payload "client_id"))
                  _ (when (not= (aget payload "iss") issuer) (throw (ex-info "iss not found" {})))
                  _ (when-not (client-id-allowed? env client-id-claim) (throw (ex-info "aud not found" {})))
                  _ (when (and (aget payload "exp") (< (aget payload "exp") now-s))
                      (throw (ex-info "exp" {})))
                  jwks-url (aget env "COGNITO_JWKS_URL")
                  jwks-keys (get-jwks-keys jwks-url)
                  matching-key (.find jwks-keys (fn [k] (= (aget k "kid") (aget header "kid"))))
                  matching-key (if matching-key
                                 matching-key
                                 (p/let [jwks-keys (get-jwks-keys jwks-url :force? true)
                                         matching-key (.find jwks-keys (fn [k] (= (aget k "kid") (aget header "kid"))))]
                                   matching-key))
                  _ (when-not matching-key (throw (ex-info "kid" {})))
                  crypto-key (import-rsa-key matching-key)
                  data (.encode text-encoder (str header-part "." payload-part))
                  signature (base64url->uint8array signature-part)
                  ok (.verify js/crypto.subtle
                              "RSASSA-PKCS1-v1_5"
                              crypto-key
                              signature
                              data)]
            (when ok
              (cache-token! token payload)
              payload)))))))
