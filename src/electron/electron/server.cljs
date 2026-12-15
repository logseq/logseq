(ns electron.server
  (:require ["@fastify/cors" :as FastifyCORS]
            ["electron" :refer [ipcMain]]
            ["fastify" :as Fastify]
            ["fs-extra" :as fs-extra]
            ["path" :as node-path]
            [camel-snake-kebab.core :as csk]
            [cljs-bean.core :as bean]
            [clojure.string :as string]
            [electron.configs :as cfgs]
            [electron.logger :as logger]
            [electron.mcp-server :as desktop-mcp-server]
            [electron.server-auth :as server-auth]
            [electron.utils :as utils]
            [electron.window :as window]
            [promesa.core :as p]))

(defonce ^:private *win (atom nil))
(defonce ^:private *server (atom nil))

(defn get-host [] (or (cfgs/get-item :server/host) "127.0.0.1"))
(defn get-port [] (or (cfgs/get-item :server/port) 12315))

(defonce *state
  (atom nil))

(defn- normalize-tokens
  [tokens]
  (if (nil? tokens)
    []
    (vec tokens)))

(defn- reset-state!
  []
  (let [cfg (cfgs/get-config)]
    (reset! *state {:status    nil                            ;; :running :starting :closing :closed :error
                    :error     nil
                    :host      (get-host)
                    :port      (get-port)
                    :tokens    (normalize-tokens (:server/tokens cfg))
                    :autostart (:server/autostart cfg)
                    :mcp-enabled? (:server/mcp-enabled? cfg)
                    :mcp-read-only? (:server/mcp-read-only? cfg)})))

(defn- set-status!
  ([status] (set-status! status nil))
  ([status error]
   (swap! *state assoc :status status :error error)))

(defn load-state-to-renderer!
  ([] (load-state-to-renderer! @*state))
  ([s]
   (doseq [^js w (window/get-all-windows)]
     (utils/send-to-renderer w :syncAPIServerState s))))

(defn set-config!
  [config]
  (when (map? config)
    (let [updates (cond-> (dissoc config :status)
                    (contains? config :tokens)
                    (update :tokens normalize-tokens))]
      (cfgs/set-items! (update-keys updates #(keyword "server" (name %))))
      ;; Publish only once the entire configuration has been saved.
      (swap! *state merge updates)
      nil)))

(defn- setup-state-watch!
  []
  (add-watch *state ::ws
             (fn [_ _ before after]
               (when (or (not= (:mcp-enabled? before) (:mcp-enabled? after))
                         (not= (:mcp-read-only? before) (:mcp-read-only? after)))
                 (desktop-mcp-server/close-all-sessions!))
               (load-state-to-renderer! after)))
  #(remove-watch *state ::ws))

(defn type-proxy-api? [s]
  (when (string? s)
    (string/starts-with? s "logseq.")))

(defn resolve-real-api-method
  [s]
  (when-not (string/blank? s)
    (if (type-proxy-api? s)
      (let [s' (string/split (string/trim s) ".")
            ns (some-> (second s') str (string/lower-case))
            method (some-> (last s') str)]
        (csk/->snake_case (str ns "@" method)))
      (string/trim s))))

(defn- validate-auth-token
  [token]
  (server-auth/validate-auth-token token (cfgs/get-item :server/tokens)))

(defn- api-pre-handler!
  [^js req ^js rep callback]
  (if (= "/" (.-url req))
    (callback)
    (try
      (let [^js headers (.-headers req)]
        (validate-auth-token (.-authorization headers))
        (callback))
      (catch js/Error e
        (-> rep
            (.code 401)
            (.send e))))))

(defonce ^:private *cid (volatile! 0))
(defn- invoke-logseq-api!
  [method args]
  (p/create
   (fn [resolve _reject]
     (let [sid        (vswap! *cid inc)
           ret-handle (fn [^js _w ret] (resolve ret))]
       (utils/send-to-renderer @*win :invokeLogseqAPI {:syncId sid :method method :args args})
       (.handleOnce ipcMain (str ::sync! sid) ret-handle)))))

(defn- api-handler!
  [^js req ^js rep]
  (if-let [^js body (.-body req)]
    (if-let [method (resolve-real-api-method (.-method body))]
      (-> (invoke-logseq-api! method (.-args body))
          (p/then #(do
                     ;; Responses with an :error key are unexpected failures from electron.listener
                     (when-let [msg (and % (aget % "error"))]
                       (.code rep 500)
                       (js/console.error "Unexpected API error:" msg))
                     (.send rep %)))
          (p/catch #(.send rep %)))
      (-> rep
          (.code 400)
          (.send (js/Error. ":method of body is missing!"))))
    (throw (js/Error. "Body{:method :args} is required!"))))

(defn close!
  []
  (when (and @*server (contains? #{:running :error nil} (:status @*state)))
    (logger/debug "[server] closing ...")
    (set-status! :closing)
    (desktop-mcp-server/close-all-sessions!)
    (-> (.close @*server)
        (p/then (fn []
                  (reset! *server nil)
                  (set-status! :closed)))
        (p/catch (fn [^js e]
                   (set-status! :running e))))))

(defn- initialize-mcp-routes [^js server]
  (let [api-fn (fn api-fn [meth args]
                 (if-let [meth' (resolve-real-api-method meth)]
                   (invoke-logseq-api! meth' args)
                   #js {:error (str "No method found for " (pr-str meth))}))
        ;; Gate requests at dispatch so changing MCP access never restarts the HTTP API.
        when-enabled (fn [handler]
                       (fn [req ^js res]
                         (if (:mcp-enabled? @*state)
                           (handler req res)
                           (.callNotFound res))))]
    (.post server "/mcp" (when-enabled #(desktop-mcp-server/handle-post-request api-fn @*state %1 %2)))
    (.get server "/mcp" (when-enabled desktop-mcp-server/handle-get-request))
    (.delete server "/mcp" (when-enabled desktop-mcp-server/handle-delete-request))))

(defn start!
  []
  (-> (p/let [_     (close!)
              _     (set-status! :starting)
              ^js s (Fastify. #js {:logger                (not utils/win32?)
                                   :requestTimeout        (* 1000 42)
                                   :forceCloseConnections true})
              ;; middlewares
              ;; Browser MCP clients must read mcp-session-id from the initialize
              ;; response and send it back on every later request, and a browser
              ;; only exposes response headers that CORS lists explicitly.
              _     (.register s FastifyCORS #js {:origin "*"
                                                :exposedHeaders #js ["mcp-session-id"]})
              ;; hooks & routes
              _     (doto s
                      (.addHook "preHandler" api-pre-handler!)
                      (.post "/api" api-handler!)
                      (.get "/" (fn [_ ^js rep]
                                  (let [html (fs-extra/readFileSync (.join node-path js/__dirname "./docs/api_server.html"))
                                        HOST (get-host)
                                        PORT (get-port)
                                        html (-> (str html)
                                                 (string/replace-first "${HOST}" HOST)
                                                 (string/replace-first "${PORT}" PORT))]
                                    (doto rep (.type "text/html")
                                          (.send html))))))
              _     (initialize-mcp-routes s)
              ;; listen port
              _     (.listen s (bean/->js (select-keys @*state [:host :port])))]
        (reset! *server s)
        (set-status! :running))
      (p/then (fn [] (logger/debug "[server] start successfully!")))
      (p/catch (fn [^js e]
                 (set-status! :error e)
                 (logger/error "[server] start error! " e)))))

(defn do-server!
  [action]
  (case (keyword action)
    :start (when (contains? #{nil :closed :error} (:status @*state))
             (start!))
    :stop (close!)
    :restart (p/do! (close!) (start!))
    :else :dune))

(defn setup!
  [^js win]
  (reset! *win win)
  (let [t (setup-state-watch!)]
    (reset-state!) t))
