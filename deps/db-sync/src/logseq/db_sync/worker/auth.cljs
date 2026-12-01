(ns logseq.db-sync.worker.auth
  (:require [clojure.string :as string]
            [logseq.common.authorization :as authorization]
            [lambdaisland.glogi :as log]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.index :as index]
            [promesa.core :as p]))

(def personal-access-token-prefix "logseq_pat_")

(defn- bearer-token [auth-header]
  (when (and (string? auth-header) (string/starts-with? auth-header "Bearer "))
    (subs auth-header 7)))

(defn token-from-request [request]
  (or (bearer-token (.get (.-headers request) "authorization"))
      (let [url (js/URL. (.-url request))]
        (.get (.-searchParams url) "token"))))

(defn- decode-jwt-part [part]
  (let [pad (if (pos? (mod (count part) 4))
              (apply str (repeat (- 4 (mod (count part) 4)) "="))
              "")
        base64 (-> (str part pad)
                   (string/replace "-" "+")
                   (string/replace "_" "/"))
        raw (js/atob base64)]
    (js/JSON.parse raw)))

(defn unsafe-jwt-claims [token]
  (try
    (when (string? token)
      (let [parts (string/split token #"\.")]
        (when (= 3 (count parts))
          (decode-jwt-part (nth parts 1)))))
    (catch :default _
      nil)))

(def ^:private recoverable-auth-errors
  #{"invalid" "iss not found" "aud not found" "exp" "kid"})

(def ^:private truthy-env-values
  #{"1" "true" "yes" "on"})

(defn- recoverable-auth-error?
  [error]
  (when error
    (let [message (or (ex-message error) (some-> error .-message))]
      (contains? recoverable-auth-errors message))))

(defn- env-flag-enabled?
  [env k]
  (let [v (some-> env (aget k))]
    (cond
      (true? v) true
      (false? v) false
      (string? v) (contains? truthy-env-values (string/lower-case v))
      :else false)))

(defn- allow-unverified-jwt-claims?
  [env]
  (env-flag-enabled? env "DB_SYNC_ALLOW_UNVERIFIED_JWT_CLAIMS"))

(defn- expired-token?
  [token]
  (when-let [claims (unsafe-jwt-claims token)]
    (let [exp (aget claims "exp")
          now-s (js/Math.floor (/ (.now js/Date) 1000))]
      (and (number? exp)
           (<= exp now-s)))))

(defn- <verified-auth-claims [request env]
  (let [token (token-from-request request)]
    (if (string? token)
      (if (expired-token? token)
        (p/resolved nil)
        (-> (authorization/verify-jwt token env)
            (p/catch (fn [error]
                       (cond
                         (recoverable-auth-error? error)
                         nil

                         (allow-unverified-jwt-claims? env)
                         (unsafe-jwt-claims token)

                         :else
                         (p/rejected error))))))
      (p/resolved nil))))

;; Owner allowlist (DB_SYNC_ALLOWED_USER_IDS)

(defn- allowed-user-ids
  "Set of Cognito subject ids from DB_SYNC_ALLOWED_USER_IDS (comma or whitespace
  separated), or nil when the variable is unset (no allowlist). A value that
  is set but names no ids (blank, or only separators) yields an empty set, so
  nobody is allowed: the allowlist fails closed, like COGNITO_CLIENT_IDS."
  [env]
  (let [v (some-> env (aget "DB_SYNC_ALLOWED_USER_IDS"))]
    (when (string? v)
      (->> (string/split v #"[\s,]+")
           (remove string/blank?)
           set))))

(defn- enforce-allowlist
  [env claims]
  (if-let [allowed (allowed-user-ids env)]
    (let [sub (some-> claims (aget "sub"))]
      (if (and (string? sub) (contains? allowed sub))
        claims
        (do
          (when claims
            (log/warn :db-sync/user-not-allowed {:sub sub}))
          nil)))
    claims))

(defn allowlisted-user?
  "True only when an owner allowlist is configured and contains user-id. The
  owner of a self-hosted server does not need the Logseq sync-group check."
  [env user-id]
  (boolean
   (when-let [allowed (allowed-user-ids env)]
     (and (string? user-id) (contains? allowed user-id)))))

(defn auth-claims [request env]
  (p/let [claims (<verified-auth-claims request env)]
    (enforce-allowlist env claims)))

(defn personal-access-token?
  [token]
  (and (string? token)
       (string/starts-with? token personal-access-token-prefix)))

(defn <sha-256-hex
  [value]
  (p/let [payload (.encode (js/TextEncoder.) value)
          digest (.digest (.-subtle js/crypto) "SHA-256" payload)]
    (->> (array-seq (js/Uint8Array. digest))
         (map (fn [octet]
                (.padStart (.toString octet 16) 2 "0")))
         (apply str))))

(defn- permission->scope
  [permission]
  (case permission
    "read" "logseq/read"
    "write" "logseq/write"
    "both" "logseq/read logseq/write"
    nil))

(defn- <semantic-auth-claims*
  [request env]
  (let [token (token-from-request request)]
    (if (personal-access-token? token)
      (if-let [db (aget env "DB")]
        (p/let [token-hash (<sha-256-hex token)
                pat (index/<personal-access-token-by-hash db token-hash)
                scope (some-> pat :permission permission->scope)]
          (when (and pat
                     scope
                     (> (:expires-at pat) (common/now-ms)))
            #js {"sub" (:user-id pat)
                 "scope" scope
                 "pat_id" (:id pat)
                 "pat_graph_id" (:graph-id pat)}))
        (p/resolved nil))
      (auth-claims request env))))

(defn semantic-auth-claims
  [request env]
  (p/let [claims (<semantic-auth-claims* request env)]
    (enforce-allowlist env claims)))
