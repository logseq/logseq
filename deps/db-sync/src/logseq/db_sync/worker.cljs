(ns logseq.db-sync.worker
  ;; Turn off false defclass errors
  {:clj-kondo/config {:linters {:unresolved-symbol {:level :off}}}}
  (:require ["cloudflare:workers" :refer [DurableObject]]
            [lambdaisland.glogi :as log]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.logging :as logging]
            [logseq.db-sync.sentry.worker :as sentry]
            [logseq.db-sync.worker.dispatch :as dispatch]
            [logseq.db-sync.worker.handler.sync :as sync-handler]
            [logseq.db-sync.worker.handler.ws :as ws-handler]
            [logseq.db-sync.worker.presence :as presence]
            [logseq.db-sync.worker.ws :as ws]
            [promesa.core :as p]
            [shadow.cljs.modern :refer (defclass)]))

(logging/install!)

(def worker
  (sentry/wrap-handler
   #js {:fetch (fn [request env _ctx]
                 (dispatch/handle-worker-fetch request env))}))

(defclass SyncDO
  (extends DurableObject)

  (constructor [this ^js state env]
               (super state env)
               (set! (.-state this) state)
               (set! (.-env this) env)
               (let [storage (.-storage state)
                     sql (.-sql storage)]
                 (set! (.-sql this)
                       #js {:exec (fn [query & args]
                                    (.apply (.-exec sql) sql (to-array (cons query args))))
                            :transaction (fn [f] (.transactionSync storage f))}))
               (set! (.-conn this) nil)
               (set! (.-schema-ready this) false)
               (let [presence (presence/presence* this)
                     sockets (.getWebSockets state)]
                 (doseq [^js ws sockets]
                   (when-let [attachment (.deserializeAttachment ws)]
                     (when-let [graph-id (presence/attachment->graph-id attachment)]
                       (aset this "graph-id" graph-id))
                     (when-let [user (presence/attachment->user attachment)]
                       (swap! presence assoc ws user))))
                 (.setWebSocketAutoResponse
                  state
                  (js/WebSocketRequestResponsePair. "ping" "pong"))))

  Object
  (fetch [this request]
         (->
          (p/do
            (if (common/upgrade-request? request)
              (ws-handler/handle-ws this request)
              (sync-handler/handle-http this request)))
          (p/catch (fn [error]
                     (let [message (cond
                                     (instance? ExceptionInfo error) (str (.-message error) " | " (pr-str (ex-data error)))
                                     (instance? js/Error error) (.-message error)
                                     :else (pr-str error))
                           stack (when (instance? js/Error error) (.-stack error))]
                       (common/json-response
                        {:error "DO internal error"
                         :debug-message message
                         :debug-stack stack}
                        500))))))
  (webSocketMessage [this ws message]
                    (letfn [(report-error [error]
                              (sentry/capture-exception! error)
                              (log/error :db-sync/ws-error error)
                              (js/console.error error)
                              (ws/send! ws {:type "error" :message "server error"}))]
                      (try
                        (let [result (ws-handler/handle-ws-message! this ws message)]
                          (when (p/promise? result)
                            (p/catch result report-error)))
                        (catch :default error
                          (report-error error)))))
  (webSocketClose [this ws _code _reason]
                  (presence/remove-presence! this ws)
                  (presence/broadcast-online-users! this))
  (webSocketError [this ws error]
                  (presence/remove-presence! this ws)
                  (presence/broadcast-online-users! this)
                  (sentry/capture-exception! error)
                  (log/error :db-sync/ws-error error)))
