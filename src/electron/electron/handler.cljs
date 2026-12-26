(ns electron.handler
  "This ns starts the event handling for the electron main process and defines
  all the application-specific event types"
  (:require ["/electron/utils" :as js-utils]
            ["@logseq/graph-lifecycle" :as lifecycle]
            ["abort-controller" :as AbortController]
            ["buffer" :as buffer]
            ["electron" :refer [app dialog ipcMain nativeTheme shell]]
            ["electron-updater" :refer [autoUpdater]]
            ["electron-window-state" :as windowStateKeeper]
            ["fs" :as fs]
            ["fs-extra" :as fs-extra]
            ["os" :as os]
            ["path" :as node-path]
            [cljs-bean.core :as bean]
            [clojure.string :as string]
            [electron.backup-file :as backup-file]
            [electron.configs :as cfgs]
            [electron.db :as db]
            [electron.db-worker :as db-worker]
            [electron.desktop-env :as desktop-env]
            [electron.embedding-server :as embedding-server]
            [electron.find-in-page :as find]
            [electron.graph-switch-flow :as graph-switch-flow]
            [electron.handler-interface :refer [handle]]
            [electron.i18n :as i18n]
            [electron.keychain :as keychain]
            [electron.logger :as logger]
            [electron.plugin :as plugin]
            [electron.server :as server]
            [electron.shell :as shell]
            [electron.spell-check :as spell-check]
            [electron.state :as state]
            [electron.utils :as utils]
            [electron.window :as win]
            [logseq.cli.common :as cli-common]
            [logseq.cli.server :as cli-server]
            [logseq.common.config :as common-config]
            [logseq.common.graph :as common-graph]
            [logseq.common.graph-registry :as graph-registry]
            [logseq.db.sqlite.util :as sqlite-util]
            [promesa.core :as p]))

(defmethod handle :mkdir [_window [_ dir]]
  (fs/mkdirSync dir))

(defmethod handle :mkdir-recur [_window [_ dir]]
  (fs/mkdirSync dir #js {:recursive true}))

(defmethod handle :readdir [_window [_ dir]]
  (common-graph/readdir dir))

(defmethod handle :listdir [_window [_ dir flat?]]
  (when (and dir (fs-extra/pathExistsSync dir))
    (js-utils/deepReadDir dir (if (boolean? flat?) flat? true))))

(defmethod handle :unlink [_window [_ repo-dir path]]
  (if (or (plugin/dotdir-file? path)
          (plugin/assetsdir-file? path))
    (fs/unlinkSync path)
    (try
      (logger/info ::unlink {:path path})
      (let [file-name   (-> (string/replace path (str repo-dir "/") "")
                            (string/replace "/" "_")
                            (string/replace "\\" "_"))
            recycle-dir (str repo-dir "/logseq/.recycle")
            _           (fs-extra/ensureDirSync recycle-dir)
            new-path    (str recycle-dir "/" file-name)]
        (fs/renameSync path new-path)
        (logger/debug ::unlink "recycle to" new-path))
      (catch :default e
        (logger/error ::unlink path e)
        nil))))

(defmethod handle :openFileInFolder [_window [_ full-path]]
  (when-let [full-path (utils/to-native-win-path! full-path)]
    (logger/info ::open-file-in-folder full-path)
    (.showItemInFolder shell full-path)))

(defmethod handle :readFile [_window [_ path]]
  (utils/read-file path))

(defmethod handle :readGraphImportSnapshot [_window [_ path]]
  (db/<read-import-snapshot path))

(defmethod handle :readFileRaw [_window [_ path]]
  (utils/read-file-raw path))

(defn writable?
  [path]
  (assert (string? path))
  (try
    (fs/accessSync path (aget fs "W_OK"))
    (catch :default _e
      false)))

(defn chmod-enabled?
  []
  (if (= nil (cfgs/get-item :feature/enable-automatic-chmod?))
    true
    (cfgs/get-item :feature/enable-automatic-chmod?)))

(defmethod handle :copyFile [_window [_ _repo from-path to-path]]
  (logger/info ::copy-file from-path to-path)
  (fs-extra/copy from-path to-path))

(defmethod handle :writeFile [window [_ repo path content]]
  (let [^js Buf (.-Buffer buffer)
        ^js content (if (instance? js/ArrayBuffer content)
                      (.from Buf content)
                      content)]
    (try
      (when (and (chmod-enabled?) (fs/existsSync path) (not (writable? path)))
        (fs/chmodSync path "644"))
      (fs/writeFileSync path content)
      (utils/fs-stat->clj path)
      (catch :default e
        (logger/warn ::write-file path e)
        (let [error-message (str e)
              backup-path (try
                            (backup-file/backup-file repo :backup-dir path (node-path/extname path) content)
                            (catch :default backup-error
                              (logger/error ::write-file "backup file failed:" backup-error)))]
          (utils/send-to-renderer window "notification"
                                  (if backup-path
                                    {:type "error"
                                     :payload (str "Write to the file " path " failed, " error-message ". A backup file was saved to " backup-path ".")
                                     :i18n-key :electron/write-file-error-with-backup
                                     :i18n-args [path error-message backup-path]}
                                    {:type "error"
                                     :payload (str "Write to the file " path " failed, " error-message)
                                     :i18n-key :electron/write-file-error
                                     :i18n-args [path error-message]})))))))

(defmethod handle :rename [_window [_ old-path new-path]]
  (logger/info ::rename "from" old-path "to" new-path)
  (fs/renameSync old-path new-path))

(defmethod handle :stat [_window [_ path]]
  (utils/fs-stat->clj path))

(defn- get-files
  "Returns vec of file-objs"
  [path]
  (->> (common-graph/get-files path)
       (map (fn [path]
              (let [stat (fs/statSync path)]
                (when-not (.isDirectory stat)
                  {:path    (utils/fix-win-path! path)
                   :content (utils/read-file path)
                   :stat    stat}))))
       (remove nil?)
       vec))

(defn open-dir-dialog
  ([] (open-dir-dialog nil))
  ([default-path]
   (p/let [default-dir (when (and (string? default-path) (not (string/blank? default-path)))
                          (-> default-path node-path/normalize node-path/dirname))
           directory-exists? (when default-dir
                               (-> (fs-extra/stat default-dir)
                                   (p/then (fn [^js stat] (.isDirectory stat)))
                                   (p/catch (constantly false))))
           opts (cond-> {:properties ["openDirectory" "createDirectory" "promptToCreate"]}
                  directory-exists? (assoc :defaultPath default-dir))
           result (.showOpenDialog dialog (bean/->js opts))
           result (get (js->clj result) "filePaths")]
     (p/resolved (first result)))))

(defn- pretty-print-js-error
  "Converts file related JS Error messages to a human readable format.
   Ex.:
   Error: EACCES: permission denied, scandir '/tmp/test'
   Permission denied for path: '/tmp/test' (Code: EACCES)"
  [e]
  (some->>
   e
   str
   ;; Message parsed as "Error: $ERROR_CODE$: $REASON$, function $PATH$"
   (re-matches #"(?:Error\: )(.+)(?:\: )(.+)(?:, \w+ )('.+')")
   rest
   (#(str (string/capitalize (second %)) " for path: " (nth % 2) " (Code: " (first %) ")"))))

(defmethod handle :openDir [^js window _messages]
  (logger/info ::open-dir "open folder selection dialog")
  (p/let [path (open-dir-dialog)
          path (utils/fix-win-path! path)]
    (logger/debug ::open-dir {:path path})
    (if path
      (try
        (p/resolved (bean/->js {:path path
                                :files (get-files path)}))
        (catch js/Error e
          (do
            (let [error-message (or (pretty-print-js-error e) (str "Unexpected error: " e))]
              (utils/send-to-renderer window "notification"
                                      {:type "error"
                                       :payload (str "Opening the specified directory failed.\n" error-message)
                                       :i18n-key :electron/open-dir-error
                                       :i18n-args [error-message]}))
            (p/rejected e))))

      (p/rejected (js/Error "path empty")))))

(defmethod handle :getFiles [_window [_ path]]
  (logger/debug ::get-files {:path path})
  (p/let [files (get-files path)]
    (bean/->js {:path path
                :files files})))

(defn get-graphs
  "Returns all graph names"
  []
  (distinct (common-graph/get-db-based-graphs)))

(defn- canonical-repo
  [graph]
  (common-config/canonicalize-db-version-repo graph))

;; TODO support alias mechanism
(defn get-graph-name
  "Given a graph's name of string, returns the graph's fullname. For example, given
  `cat`, returns `logseq_db_cat`.  Returns `nil` if no such graph exists."
  [graph-identifier]
  (or (:repo (graph-registry/resolve-target
              (cfgs/read-graph-registry)
              {:graph-identifier graph-identifier}))
      (when-let [repo (canonical-repo graph-identifier)]
        (let [graph-name (common-config/strip-leading-db-version-prefix repo)]
          (->> (get-graphs)
               (some #(when (or
                             (= (utils/normalize-lc %) (utils/normalize-lc repo))
                             (string/ends-with? (utils/normalize-lc %)
                                                (str "/" (utils/normalize-lc graph-name))))
                        %)))))))

(defmethod handle :getGraphs [_window [_]]
  (get-graphs))

(defmethod handle :upsertGraphRegistryEntry [_window [_ entry]]
  (cfgs/upsert-graph-registry-entry! entry))

(defn- notify-graph-lifecycle!
  [repo lifecycle-state]
  (doseq [^js window (win/get-all-windows)]
    (.send (.-webContents window) "graph-lifecycle"
           (clj->js {:repo repo :phase (:phase lifecycle-state)
                     :generation (:generation lifecycle-state)}))))

(defmethod handle :deleteGraph [_window [_ graph expected-generation]]
  (when-let [repo (canonical-repo graph)]
    (let [graphs-dir (common-graph/get-db-graphs-dir)
          current (lifecycle/snapshot (cli-server/resolve-storage {}) repo)
          generation (when current (.-generation current))]
      (when (and expected-generation (not= expected-generation generation))
        (throw (ex-info "Graph generation changed" {:code :graph-not-exists :repo repo})))
      (db-worker/invalidate-repo! db-worker/manager repo)
      (notify-graph-lifecycle! repo {:phase "deleting" :generation generation})
      (cli-common/<unlink-graph!
       graphs-dir repo
       (fn []
         (notify-graph-lifecycle! repo {:phase "deleted" :generation generation})
         #js {:ok true})
       expected-generation))))

(defmethod handle :createGraph [_window [_ repo exclusive?]]
  (lifecycle/createGraph (cli-server/resolve-storage {}) (canonical-repo repo) (true? exclusive?)))

;; DB related IPCs start

(defn stop-all-db-workers!
  []
  (db-worker/stop-all-managed!))

(defmethod handle :db-worker-runtime [^js window [_ repo opts]]
  (if (string/blank? repo)
    (p/rejected (ex-info "repo is required" {:code :missing-repo}))
    (p/let [embedding-endpoint (when (cfgs/semantic-search-enabled?)
                                 (embedding-server/ensure-endpoint! app))]
      (p/let [runtime (db-worker/ensure-runtime! (canonical-repo repo)
                                                 (.-id window)
                                                 (cond-> {:generation (:generation opts)
                                                          :on-graph-lifecycle! notify-graph-lifecycle!}
                                                   embedding-endpoint
                                                   (assoc :embedding-endpoint embedding-endpoint
                                                          :embedding-model-id (.-LOGSEQ_EMBEDDING_MODEL js/process.env))))]
        (select-keys runtime [:repo :root-dir :generation :base-url :auth-token :owned?])))))

(defmethod handle :releaseDbWorkerRuntime [^js window [_ repo]]
  (if (string/blank? repo)
    (p/rejected (ex-info "repo is required" {:code :missing-repo}))
    (db-worker/release-runtime! (canonical-repo repo) (.-id window))))

(defmethod handle :db-export [window [_ repo force-backup?]]
  (when-let [repo (canonical-repo repo)]
    (db/ensure-graph-dir! repo)
    (db/backup-db-via-worker! repo (.-id window) {:force-backup? force-backup?})))

(defmethod handle :db-export-as [window [_ repo filename]]
  (when-let [repo (canonical-repo repo)]
    (db/export-db-to-export-dir-via-worker! repo (.-id window) filename)))

(defmethod handle :db-get [_window [_ repo]]
  (when-let [repo (canonical-repo repo)]
    (logger/warn ::db-get-compat
                 {:repo repo
                  :message "legacy db-get IPC path invoked; desktop should use db-worker runtime"})
    (db/get-db repo)))

;; DB related IPCs End

(defmethod handle :openDialog [^js _window [_ default-path]]
  (open-dir-dialog default-path))

(defmethod handle :showOpenDialog [_window [_ options]]
  (p/let [^js result (.showOpenDialog dialog (bean/->js options))]
    (bean/->clj result)))

(defmethod handle :getLogseqDotDirRoot []
  (utils/get-ls-dotdir-root))

(defmethod handle :setProxy [_win [_ options]]
  ;; options: {:type "system" | "direct" | "socks5" | "http" | ... }
  (p/do!
   (utils/<set-proxy options)
   (utils/save-proxy-settings options)))

(defmethod handle :testProxyUrl [_win [_ url options]]
  (let [start-ms (.getTime (js/Date.))]
    (-> (utils/fetch url {:proxy options})
        (p/timeout 10000)
        (p/then (fn [resp]
                  (let [code (.-status resp)
                        response-ms (- (.getTime (js/Date.)) start-ms)]
                    (if (<= 200 code 299)
                      {:code code
                       :response-ms response-ms}
                      (p/rejected (js/Error. (str "HTTP status " code)))))))
        (p/catch (fn [e]
                   (if (instance? p/TimeoutException e)
                     (p/rejected (js/Error. "Timeout"))
                     (p/rejected e)))))))

(defmethod handle :httpFetchJSON [_win [_ url options]]
  (p/let [res (utils/fetch url options)
          json (.json res)]
    json))

(defmethod handle :getUserDefaultPlugins []
  (utils/get-ls-default-plugins))

(defmethod handle :validateUserExternalPlugins [_win [_ urls]]
  (zipmap urls (for [url urls]
                 (try
                   (and (fs-extra/pathExistsSync url)
                        (fs-extra/pathExistsSync (node-path/join url "package.json")))
                   (catch :default _e false)))))

(defmethod handle :relaunchApp []
  (.relaunch app) (.quit app))

(defmethod handle :quitApp []
  (.quit app))

(defn- enabling-semantic-search?
  [k v]
  (and (= k :feature/enable-semantic-search?)
       (true? v)))

(defmethod handle :userAppCfgs [window [_ k v]]
  (let [config (cfgs/get-config)]
    (if-let [k (and k (keyword k))]
      (if-not (nil? v)
        (p/let [python-available? (if (enabling-semantic-search? k v)
                                    (embedding-server/python-command-available! "python3")
                                    true)]
          (if-not python-available?
            (p/rejected (ex-info "python3 is required to enable semantic search"
                                 {:code :missing-python3}))
            (do (cfgs/set-item! k v)
                (when (= k :spell-check)
                  (spell-check/apply-window-spellcheck! window (spell-check/session-spellcheck-enabled? v)))
                (when (and (= k :feature/enable-semantic-search?)
                           (false? v))
                  (embedding-server/stop!))
                (state/set-state! [:config k] v)
                nil)))
        (cfgs/get-item k))
      config)))

(defmethod handle :getAppBaseInfo [^js win [_ _opts]]
  (p/let [desktop-env (desktop-env/<detect-desktop-env!)]
    (win/note-desktop-env! desktop-env)
    (when (and win (not (.isDestroyed win)))
      {:isFullScreen (.isFullScreen win)
       :isMaximized (.isMaximized win)
       :isFocused (.isFocused win)
       :csdRoundingMode (or (aget win "__lsCsdRoundingMode") "none")
       :platform (.-platform js/process)
       :arch (.-arch js/process)
       :shouldUseDarkColors (.-shouldUseDarkColors nativeTheme)
       :desktopEnv desktop-env})))

(defmethod handle :setNativeThemeSource [sender-win [_ source]]
  (when (contains? #{"system" "light" "dark"} source)
    (set! (.-themeSource nativeTheme) source)
    (let [should-use-dark? (.-shouldUseDarkColors nativeTheme)
          payload #js {:source source
                       :shouldUseDarkColors should-use-dark?}]
      (doseq [^js w (win/get-all-windows)]
        (when (and w
                   (not= w sender-win)
                   (not (.isDestroyed w)))
          (.send (.-webContents w) "theme-mode-updated" payload)))
      should-use-dark?)))

(defmethod handle :getAssetsFiles [^js win [_ {:keys [exts]}]]
  (when-let [graph-path (state/get-window-graph-path win)]
    (when-let [assets-path (.join node-path graph-path "assets")]
      (when (fs-extra/pathExistsSync assets-path)
        (p/let [^js files (js-utils/getAllFiles assets-path (clj->js exts))]
          files)))))

(defn set-current-graph!
  [window graph-path]
  (swap! state/state assoc-in [:window/graph window] graph-path)
  nil)

(defmethod handle :setCurrentGraph [^js window [_ graph-name]]
  (let [next-graph-path (when graph-name (utils/get-graph-dir graph-name))
        current-graph-path (state/get-window-graph-path window)
        release-runtime? (graph-switch-flow/release-runtime-on-set-current-graph?
                          {:previous-graph-path current-graph-path
                           :next-graph-path next-graph-path})]
    (p/let [_ (when release-runtime?
                (db-worker/release-window! (.-id window)))]
      (db/sync-auto-backup-repo! (.-id window) graph-name)
      (if next-graph-path
        (set-current-graph! window next-graph-path)
        (state/close-window! window))
      nil)))

(defmethod handle :updateElectronLocale [_window [_ locale]]
  (i18n/update-locale! locale))

(defmethod handle :runCli [window [_ {:keys [command args returnResult]}]]
  (try
    (let [on-data-handler (fn [message]
                            (let [result (str "Running " command ": " message)]
                              (when returnResult
                                (utils/send-to-renderer window "notification"
                                                        {:type    "success"
                                                         :payload result}))))
          deferred        (p/deferred)
          on-exit-handler (fn [code]
                            (p/resolve! deferred code))
          _job            (shell/run-command-safely! command args on-data-handler on-exit-handler)]
      deferred)
    (catch js/Error e
      (utils/send-to-renderer window "notification"
                              {:type    "error"
                               :payload (.-message e)}))))

(defmethod handle :installMarketPlugin [_ [_ manifest]]
  (plugin/install-or-update! manifest))

(defmethod handle :updateMarketPlugin [_ [_ pkg]]
  (plugin/install-or-update! pkg))

(defmethod handle :uninstallMarketPlugin [_ [_ id]]
  (plugin/uninstall! id))

(def *request-abort-signals (atom {}))

(defn- response-headers->map
  [^js headers]
  (let [result (atom {})]
    (when headers
      (.forEach headers (fn [value key]
                          (swap! result assoc key value))))
    @result))

(defn- request-body->js
  [payload]
  (cond
    (nil? payload) nil
    (string? payload) payload
    (instance? js/ArrayBuffer payload) payload
    (js/ArrayBuffer.isView payload) payload
    :else (js/JSON.stringify (bean/->js payload))))

(defn- read-response-body
  [^js res type method]
  (if (or (= :HEAD method) (contains? #{204 205} (.-status res)))
    (p/resolved nil)
    (case type
      :json
      (.json res)

      :arraybuffer
      (.arrayBuffer res)

      :base64
      (-> (.arrayBuffer res)
          (p/then #(-> (js/Buffer.from %)
                       (.toString "base64"))))

      :text
      (.text res))))

(defmethod handle :httpRequest [_ [_ req-id opts]]
  (let [{:keys [url abortable method data body returnType headers timeout includeResponse]} opts]
    (when-let [[method type] (and (not (string/blank? url))
                                  [(keyword (string/upper-case (or method "GET")))
                                   (keyword (string/lower-case (or returnType "json")))])]
      (let [payload (if (some? body) body data)
            timeout (when (and (number? timeout) (pos? timeout)) timeout)
            ^js controller (when (or abortable timeout) (AbortController.))
            timeout-id (when (and timeout controller)
                         (js/setTimeout #(.abort controller) timeout))]
        (when controller
          (swap! *request-abort-signals assoc req-id controller))
        (-> (utils/fetch url
                         (-> {:method  method
                              :headers (and headers (bean/->js headers))}
                             (merge (when (and (not (contains? #{:GET :HEAD} method)) (some? payload))
                                      {:body (request-body->js payload)})

                                    (when controller
                                      {:signal (.-signal controller)}))))
            (p/then (fn [^js res]
                      (p/let [payload (read-response-body res type method)]
                        (if includeResponse
                          {:status (.-status res)
                           :statusText (.-statusText res)
                           :ok (.-ok res)
                           :url (.-url res)
                           :headers (response-headers->map (.-headers res))
                           :body payload}
                          payload))))
            (p/catch
             (fn [^js e]
             ;; TODO: handle special cases
               (throw e)))
            (p/finally
              (fn []
                (when timeout-id
                  (js/clearTimeout timeout-id))
                (swap! *request-abort-signals dissoc req-id))))))))

(defmethod handle :httpRequestAbort [_ [_ req-id]]
  (when-let [^js controller (get @*request-abort-signals req-id)]
    (.abort controller)))

(defmethod handle :quitAndInstall []
  (logger/info ::quick-and-install)
  ;; https://www.electron.build/electron-updater.class.appupdater#quitandinstall
  (.quitAndInstall autoUpdater false true))

;; The graphHas* events are not used but maybe useful later?
(defmethod handle :graphHasOtherWindow [^js win [_ graph]]
  (let [dir (utils/get-graph-dir graph)]
    (win/graph-has-other-windows? win dir)))

(defmethod handle :graphHasMultipleWindows [^js _win [_ graph]]
  (let [dir (utils/get-graph-dir graph)
        windows (win/get-graph-all-windows dir)]
    (> (count windows) 1)))

(defn open-new-window!
  [repo]
  (let [win (win/create-main-window! win/MAIN_WINDOW_ENTRY {:graph repo})]
    (win/on-close-actions! win)
    (win/setup-window-listeners! win)
    win))

(defmethod handle :openNewWindow [_window [_ repo]]
  (logger/info ::open-new-window)
  (open-new-window! repo)
  nil)

(defmethod handle :graphReady [window [_ graph-name]]
  (when-let [f (:window/once-graph-ready @state/state)]
    (f window graph-name)
    (state/set-state! :window/once-graph-ready nil)))

(defmethod handle :window-minimize [^js win]
  (.minimize win))

(defmethod handle :window-toggle-maximized [^js win]
  (if (.isMaximized win)
    (.unmaximize win)
    (.maximize win)))

(defmethod handle :window-toggle-fullscreen [^js win]
  (.setFullScreen win (not (.isFullScreen win))))

(defmethod handle :window-close [^js win]
  (.close win))

(defmethod handle :set-window-title [^js win [_ title]]
  (when (and win (string? title) (not (.isDestroyed win)))
    (.setTitle win title)))

(defmethod handle :theme-loaded [^js win]
  (.manage (windowStateKeeper) win))

(defmethod handle :keychain/save-e2ee-password [_window [_ key encrypted-text]]
  (keychain/<set-password! key encrypted-text))

(defmethod handle :keychain/get-e2ee-password [_window [_ key]]
  (keychain/<get-password key))

(defmethod handle :keychain/delete-e2ee-password [_window [_ key]]
  (keychain/<delete-password! key))

(defmethod handle :default [args]
  (logger/error "Error: no ipc handler for:" args))

(defmethod handle :find-in-page [^js win [_ search option]]
  (find/find! win search (bean/->js option)))

(defmethod handle :clear-find-in-page [^js win [_]]
  (find/clear! win))

(defmethod handle :server/load-state []
  (server/load-state-to-renderer!))

(defmethod handle :server/do [^js _win [_ action]]
  (server/do-server! action))

(defmethod handle :server/set-config [^js _win [_ config]]
  (server/set-config! config))

(defmethod handle :system/info [^js _win _]
  {:home-dir (.homedir os)
   :graphs-dir (common-graph/get-db-graphs-dir)})

(defmethod handle :window/open-blank-callback [^js win [_ _type]]
  (win/setup-window-listeners! win) nil)

(defn- decode-main-ipc-message
  [args-js]
  (if (string? args-js)
    (sqlite-util/read-transit-str args-js)
    (bean/->clj args-js)))

(defn- command-name
  [message]
  (let [command (first message)]
    (cond
      (keyword? command) (name command)
      (string? command) command
      :else nil)))

(defn set-ipc-handler! [window]
  (let [main-channel "main"]
    (.handle ipcMain main-channel
             (fn [^js event args-js]
               (let [message* (volatile! nil)]
                 (->
                  (p/let [message (decode-main-ipc-message args-js)
                          _ (vreset! message* message)
                          result (handle (or (utils/get-win-from-sender event) window) message)]
                    (if (= (some-> message last keyword) :js-obj)
                      (bean/->js result)
                      (sqlite-util/write-transit-str result)))
                  (p/catch (fn [e]
                             (let [command (command-name @message*)]
                               (when-not (contains? #{"mkdir" "stat"} command)
                                 (logger/error "IPC error: " {:event event
                                                              :args args-js}
                                               e)
                                 (throw e)))))))))
    #(.removeHandler ipcMain main-channel)))
