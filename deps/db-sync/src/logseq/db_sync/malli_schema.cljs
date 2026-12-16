(ns logseq.db-sync.malli-schema
  (:require [malli.core :as ma]
            [malli.transform :as mt]))

(def tx-entry-schema
  [:map
   [:tx-id {:optional true} :uuid]
   [:tx :string]
   [:outliner-op {:optional true} [:maybe :keyword]]])

(def tx-log-entry-schema
  [:map
   [:tx-id {:optional true} :uuid]
   [:t :int]
   [:tx :string]
   [:outliner-op {:optional true} [:maybe :keyword]]])

(def client-revision-entry
  [:client-revision {:optional true} :string])

(def ws-client-message-schema
  [:multi {:dispatch :type}
   ["hello"
    [:map
     [:type [:= "hello"]]
     [:client :string]]]
   ["presence"
    [:map
     [:type [:= "presence"]]
     [:editing-block-uuid {:optional true} [:maybe :string]]]]
   ["pull"
    [:map
     [:type [:= "pull"]]
     [:since {:optional true} :int]]]
   ["tx/batch"
    [:map
     [:type [:= "tx/batch"]]
     client-revision-entry
     [:t-before :int]
     [:txs [:sequential tx-entry-schema]]]]
   ["ping"
    [:map
     [:type [:= "ping"]]]]])

(def tx-reject-reason-schema
  [:enum "stale"
   "empty tx data"
   "invalid tx"
   "invalid t-before"
   "db transact failed"
   "snapshot upload in progress"])

(def tx-reject-schema
  [:map
   [:type [:= "tx/reject"]]
   [:reason tx-reject-reason-schema]
   [:t {:optional true} :int]
   [:success-tx-ids {:optional true} [:sequential :uuid]]
   [:failed-tx-id {:optional true} :uuid]
   [:retryable {:optional true} :boolean]
   [:missing-block-uuids {:optional true} [:sequential :uuid]]
   [:error-detail {:optional true} :string]
   [:data {:optional true} :string]])

(def user-presence-schema
  [:map
   [:user-id :string]
   [:email {:optional true} [:maybe :string]]
   [:username {:optional true} [:maybe :string]]
   [:name {:optional true} [:maybe :string]]])

(def online-users-schema
  [:map
   [:type [:= "online-users"]]
   [:online-users [:sequential user-presence-schema]]])

(def pull-ok-schema
  [:map
   [:type [:= "pull/ok"]]
   [:t :int]
   [:head-t {:optional true} :int]
   [:checksum {:optional true} :string]
   [:txs [:sequential tx-log-entry-schema]]])

(def history-entity-version-row-schema
  [:map
   [:version :int]
   [:eid :int]
   [:uuid :string]
   [:page-eid [:maybe :int]]
   [:parent-eid [:maybe :int]]
   [:page-uuid [:maybe :string]]
   [:parent-uuid [:maybe :string]]
   [:payload [:maybe :string]]
   [:baseline-page-eid [:maybe :int]]
   [:baseline-parent-eid [:maybe :int]]
   [:baseline-page-uuid [:maybe :string]]
   [:baseline-parent-uuid [:maybe :string]]
   [:baseline-payload [:maybe :string]]
   [:title {:optional true} [:maybe :string]]
   [:block-order {:optional true} [:maybe :string]]
   [:baseline-title {:optional true} [:maybe :string]]
   [:baseline-block-order {:optional true} [:maybe :string]]])

(def page-history-projection-ok-schema
  [:map
   [:type [:= "history/page-projection/ok"]]
   [:rows [:sequential history-entity-version-row-schema]]
   [:retention-before :int]
   [:head-version :int]
   [:page-uuid :string]])

(def entity-history-projection-ok-schema
  [:map
   [:type [:= "history/entity-projection/ok"]]
   [:rows [:sequential history-entity-version-row-schema]]
   [:retention-before :int]
   [:head-version :int]])

(def history-version-schema
  [:map
   [:tx-id {:optional true} :uuid]
   [:t :int]
   [:created-at [:maybe :int]]
   [:outliner-op {:optional true} [:maybe :keyword]]
   [:username {:optional true} [:maybe :string]]])

(def page-history-ok-schema
  [:map
   [:type [:= "history/page/ok"]]
   [:versions [:sequential history-version-schema]]])

(def tx-batch-ok-schema
  [:map
   [:type [:= "tx/batch/ok"]]
   [:t-before {:optional true} :int]
   [:t :int]
   [:checksum {:optional true} :string]
   [:txs {:optional true} [:sequential tx-log-entry-schema]]])

(def ws-server-message-schema
  [:multi {:dispatch :type}
   ["hello"
    [:map
     [:type [:= "hello"]]
     [:t :int]
     [:checksum {:optional true} :string]]]
   ["online-users" online-users-schema]
   ["presence"
    [:map
     [:type [:= "presence"]]
     [:user-id :string]
     [:editing-block-uuid [:maybe :string]]]]
   ["pull/ok" pull-ok-schema]
   ["tx/batch/ok" tx-batch-ok-schema]
   ["changed"
    [:map
     [:type [:= "changed"]]
     [:t :int]]]
   ["tx/reject" tx-reject-schema]
   ["pong"
    [:map
     [:type [:= "pong"]]]]
   ["error"
    [:map
     [:type [:= "error"]]
     [:message :string]]]])

(def http-error-response-schema
  [:map
   [:error :string]])

(def http-ok-response-schema
  [:map
   [:ok :boolean]])

(def graph-member-role-schema
  [:enum "manager" "member"])

(def graph-info-schema
  [:map
   [:graph-id :string]
   [:graph-name :string]
   [:schema-version {:optional true} [:maybe :string]]
   [:graph-e2ee? {:optional true} :boolean]
   [:graph-ready-for-use? {:optional true} :boolean]
   [:role {:optional true} [:maybe graph-member-role-schema]]
   [:invited-by {:optional true} [:maybe :string]]
   [:created-at :int]
   [:updated-at :int]])

(def graph-member-info-schema
  [:map
   [:user-id :string]
   [:graph-id :string]
   [:role graph-member-role-schema]
   [:invited-by {:optional true} [:maybe :string]]
   [:created-at :int]
   [:email {:optional true} [:maybe :string]]
   [:username {:optional true} [:maybe :string]]])

(def graph-members-list-response-schema
  [:map
   [:members [:sequential graph-member-info-schema]]])

(def graphs-list-response-schema
  [:map
   [:graphs [:sequential graph-info-schema]]
   [:user-rsa-keys-exists? {:optional true} :boolean]])

(def graph-create-request-schema
  [:map
   [:graph-name :string]
   [:creation-id {:optional true} :string]
   [:schema-version {:optional true} [:maybe :string]]
   [:graph-e2ee? {:optional true} :boolean]
   [:graph-ready-for-use? {:optional true} :boolean]])

(def graph-create-response-schema
  [:map
   [:graph-id :string]
   [:graph-e2ee? {:optional true} :boolean]
   [:graph-ready-for-use? {:optional true} :boolean]])

(def graph-access-response-schema http-ok-response-schema)

(def graph-delete-response-schema
  [:map
   [:graph-id :string]
   [:deleted :boolean]])

(def graph-member-create-request-schema
  [:or
   [:map
    [:user-id :string]
    [:role {:optional true} graph-member-role-schema]]
   [:map
    [:email :string]
    [:role {:optional true} graph-member-role-schema]]])

(def graph-member-update-request-schema
  [:map
   [:role graph-member-role-schema]])

(def tx-batch-request-schema
  [:map
   client-revision-entry
   [:t-before :int]
   [:txs [:sequential tx-entry-schema]]])

(def e2ee-user-key-request-schema
  [:map
   [:public-key :string]
   [:encrypted-private-key :string]
   [:reset-private-key {:optional true} :boolean]])

(def e2ee-user-key-response-schema
  [:map
   [:public-key {:optional true} [:maybe :string]]
   [:encrypted-private-key {:optional true} [:maybe :string]]])

(def e2ee-user-public-key-response-schema
  [:map
   [:public-key {:optional true} [:maybe :string]]])

(def e2ee-graph-aes-key-request-schema
  [:map
   [:encrypted-aes-key :string]])

(def e2ee-graph-aes-key-response-schema
  [:map
   [:encrypted-aes-key {:optional true} [:maybe :string]]
   ;; base64 of the raw RSA-OAEP wrapped AES key, for agents that unwrap
   ;; client-side with their RSA private key (no transit parsing needed)
   [:encrypted-aes-key-base64 {:optional true} [:maybe :string]]])

(def e2ee-grant-access-entry-schema
  [:map
   [:email :string]
   [:encrypted-aes-key :string]])

(def e2ee-grant-access-request-schema
  [:map
   [:target-user-email+encrypted-aes-key-coll [:sequential e2ee-grant-access-entry-schema]]])

(def e2ee-grant-access-response-schema
  [:map
   [:ok :boolean]
   [:missing-users {:optional true} [:sequential :string]]])

(def snapshot-download-response-schema
  [:map
   [:ok :boolean]
   [:t :int]
   [:key :string]
   [:url :string]
   [:content-encoding {:optional true} [:maybe :string]]])

(def snapshot-upload-response-schema
  [:map
   [:ok :boolean]
   [:count :int]])

(def asset-get-response-schema
  [:or
   :any
   http-error-response-schema])

(def http-request-schemas
  {:graphs/create graph-create-request-schema
   :graph-members/create graph-member-create-request-schema
   :graph-members/update graph-member-update-request-schema
   :sync/tx-batch tx-batch-request-schema
   :e2ee/user-keys e2ee-user-key-request-schema
   :e2ee/graph-aes-key e2ee-graph-aes-key-request-schema
   :e2ee/grant-access e2ee-grant-access-request-schema})

(def http-response-schemas
  {:graphs/list graphs-list-response-schema
   :graphs/create graph-create-response-schema
   :graphs/access graph-access-response-schema
   :graphs/delete graph-delete-response-schema
   :graph-members/list graph-members-list-response-schema
   :graph-members/create http-ok-response-schema
   :graph-members/update http-ok-response-schema
   :graph-members/delete http-ok-response-schema
   :worker/health http-ok-response-schema
   :sync/health http-ok-response-schema
   :sync/pull pull-ok-schema
   :sync/page-history page-history-ok-schema
   :sync/page-history-projection page-history-projection-ok-schema
   :sync/entity-history-projection entity-history-projection-ok-schema
   :sync/tx-batch [:or tx-batch-ok-schema tx-reject-schema http-error-response-schema]
   :sync/tx-receipts [:map
                      [:through :int]
                      [:receipts [:sequential [:map [:tx-id :string] [:t :int]]]]]
   :sync/snapshot-download snapshot-download-response-schema
   :sync/snapshot-upload snapshot-upload-response-schema
   :sync/admin-reset http-ok-response-schema
   :e2ee/user-keys e2ee-user-key-response-schema
   :e2ee/user-public-key e2ee-user-public-key-response-schema
   :e2ee/graph-aes-key e2ee-graph-aes-key-response-schema
   :e2ee/grant-access e2ee-grant-access-response-schema
   :assets/get asset-get-response-schema
   :assets/put http-ok-response-schema
   :assets/delete http-ok-response-schema
   :error http-error-response-schema})

(def ^:private json-transformer
  (mt/transformer
   {:name :db-sync/json}
   mt/json-transformer))

(defn- ->coercer [schema]
  (ma/coercer schema json-transformer nil
              #(ma/-fail! ::db-sync-malli-coerce
                          (select-keys % [:value]))))

(def ws-client-message-coercer (->coercer ws-client-message-schema))
(def ws-server-message-coercer (->coercer ws-server-message-schema))

(def http-request-coercers
  (into {}
        (map (fn [[k schema]] [k (->coercer schema)]))
        http-request-schemas))

(def http-response-coercers
  (into {}
        (map (fn [[k schema]] [k (->coercer schema)]))
        http-response-schemas))
