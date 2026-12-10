(ns logseq.db-sync.worker.handler.ws
  (:require [logseq.db-sync.protocol :as protocol]
            [logseq.db-sync.worker.auth :as auth]
            [logseq.db-sync.worker.handler.sync :as sync-handler]
            [logseq.db-sync.worker.http :as http]
            [logseq.db-sync.worker.presence :as presence]
            [logseq.db-sync.worker.ws :as ws]
            [promesa.core :as p]))

(defn- dispatch-ws-message! [^js self ^js ws raw]
  (let [message (-> raw protocol/parse-message ws/coerce-ws-client-message)]
    (cond
      (not (map? message))
      (ws/send! ws {:type "error" :message "invalid request"})

      (and (contains? #{"hello" "pull"} (:type message))
           (not (sync-handler/snapshot-upload-finished? self)))
      (.close ws 1013 "snapshot upload in progress")

      :else
      (case (:type message)
        "hello"
        (let [checksum (sync-handler/current-checksum self)]
          (ws/send! ws (cond-> {:type "hello"
                                :t (sync-handler/t-now self)}
                         (string? checksum) (assoc :checksum checksum))))

        "ping"
        (ws/send! ws {:type "pong"})

        "presence"
        (when-let [user-id (:user-id (presence/get-user self ws))]
          (presence/update-presence! self ws {:editing-block-uuid (:editing-block-uuid message)})
          ;; Peers track a single marker per account. A stopped session
          ;; leaves the marker on another editing session, if any.
          (ws/broadcast! self ws
                         {:type "presence"
                          :user-id user-id
                          :editing-block-uuid (or (:editing-block-uuid (presence/get-user self ws))
                                                  (presence/editing-block-for-user self user-id))}))

        "pull"
        (let [raw-since (:since message)
              since (if (some? raw-since) (sync-handler/parse-int raw-since) 0)]
          (if (or (and (some? raw-since) (not (number? since))) (neg? since))
            (ws/send! ws {:type "error" :message "invalid since"})
            (let [response (sync-handler/pull-response self since)]
              (ws/send! ws response)
              ;; Clients that follow changed notifications also continue the pull.
              (when-let [head-t (:head-t response)]
                (ws/send! ws {:type "changed" :t head-t})))))

        ;; "snapshot"
        ;; (send! ws (snapshot-response self))

        "tx/batch"
        (let [txs (:txs message)
              user (presence/get-user self ws)
              t-before (sync-handler/parse-int (:t-before message))]
          (if (sequential? txs)
            (ws/send! ws (sync-handler/handle-tx-batch!
                          self
                          ws
                          txs
                          t-before
                          (cond-> {:graph-id (or (aget self "graph-id")
                                                 (when (some? (.-deserializeAttachment ws))
                                                   (presence/attachment->graph-id (.deserializeAttachment ws))))}
                            (:client-revision message)
                            (assoc :client-revision (:client-revision message))
                            (:user-id user)
                            (assoc :account (:user-id user))
                            (:username user)
                            (assoc :username (:username user)))))
            (ws/send! ws {:type "tx/reject" :reason "invalid tx"})))

        (ws/send! ws {:type "error" :message "unknown type"})))))

(defn handle-ws-message! [^js self ^js ws raw]
  (if (or (.-ws-admitted? self) (nil? (some-> self .-env (aget "DB"))))
    (dispatch-ws-message! self ws raw)
    (let [graph-id (or (aget self "graph-id")
                       (when-let [attachment (.deserializeAttachment ws)]
                         (presence/attachment->graph-id attachment)))]
      (p/let [ready? (and graph-id (sync-handler/<ready-for-sync? self graph-id))]
        (if ready?
          (do
            (set! (.-ws-admitted? self) true)
            (dispatch-ws-message! self ws raw))
          (.close ws 1013 "graph not ready"))))))

(defn handle-ws [^js self request]
  (let [graph-id (sync-handler/graph-id-from-request request)]
    (p/let [ready-for-sync? (sync-handler/<ready-for-sync? self graph-id)]
      (if-not ready-for-sync?
        (http/error-response "graph not ready" 409)
        (let [pair (js/WebSocketPair.)
              client (aget pair 0)
              server (aget pair 1)
              state (.-state self)]
          (aset self "graph-id" graph-id)
          (set! (.-ws-admitted? self) true)
          (.acceptWebSocket state server)
          (let [token (auth/token-from-request request)
                claims (auth/unsafe-jwt-claims token)
                user (presence/claims->user claims)]
            (when user
              (presence/add-presence! self server user))
            (presence/broadcast-online-users! self)
            (js/Response. nil #js {:status 101 :webSocket client})))))))
