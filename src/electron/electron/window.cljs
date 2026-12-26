(ns electron.window
  (:require ["electron" :refer [BrowserWindow app session shell dialog nativeTheme] :as electron]
            ["electron-window-state" :as windowStateKeeper]
            ["path" :as node-path]
            ["url" :as URL]
            [cljs-bean.core :as bean]
            [clojure.string :as string]
            [electron.configs :as cfgs]
            [electron.context-menu :as context-menu]
            [electron.db-worker :as db-worker]
            [electron.desktop-env :as desktop-env]
            [electron.i18n :refer [t]]
            [electron.logger :as logger]
            [electron.spell-check :as spell-check]
            [electron.state :as state]
            [electron.window-show :as window-show]
            [electron.utils :refer [mac? win32? linux? dev? open] :as utils]
            [promesa.core :as p]))

(defonce *quitting? (atom false))
(defonce ^:private *last-desktop-env (atom nil))
(defonce ^:private *desktop-env-req-seq (atom 0))
(defonce ^:private *desktop-env-refresh-timer (atom nil))

(def MAIN_WINDOW_ENTRY (if dev?
                         ;; Use index.html to test plugins on development mode
                         "http://localhost:3001"
                         ;; Loading the renderer through Logseq's privileged
                         ;; scheme keeps the parent origin non-opaque for
                         ;; plugin iframe postMessage handshakes.
                         "lsp://logseq.com/index.html"))

(defn create-main-window!
  ([]
   (create-main-window! MAIN_WINDOW_ENTRY nil))
  ([url]
   (create-main-window! url nil))
  ([url {:keys [graph] :as opts}]
   (let [win-state (windowStateKeeper (clj->js {:defaultWidth 980 :defaultHeight 700}))
         native-titlebar? (cfgs/get-item :window/native-titlebar?)
         desktop-family (desktop-env/desktop-family)
         sess-type (desktop-env/session-type)
         platform-style (desktop-env/effective-platform-style
                         {:platform (.-platform js/process)
                          :desktop-family desktop-family
                          :configured (cfgs/get-item :window/adwaita-style?)})
         native-csd-rounded-shadow? (desktop-env/native-linux-csd-rounded-shadow?)
         rounding-mode (desktop-env/csd-rounding-mode
                        {:linux? linux?
                         :platform-style platform-style
                         :native-titlebar? native-titlebar?
                         :native-csd-rounded-shadow? native-csd-rounded-shadow?
                         :session-type sess-type
                         :desktop-family desktop-family})
         transparent? (= :css-transparent rounding-mode)
         bg-color (desktop-env/initial-window-background-color
                   {:dark? (.-shouldUseDarkColors nativeTheme)
                    :transparent? transparent?})
         url (if graph (str url "#/?graph=" (js/encodeURIComponent graph)) url)
         spell-check-cfg (cfgs/get-item :spell-check)
         spell-check-enabled? (spell-check/session-spellcheck-enabled? spell-check-cfg)
         [initial-spell-check-enabled? ready-spell-check-enabled?]
         (spell-check/startup-spellcheck-states linux? spell-check-enabled?)
         win-opts  (cond->
                    {:backgroundColor      bg-color ; SEE https://www.electronjs.org/docs/latest/faq#the-font-looks-blurry-what-is-this-and-what-can-i-do
                     :transparent          transparent?
                     :width                (.-width win-state)
                     :height               (.-height win-state)
                     :frame                (or mac? native-titlebar?)
                     :titleBarStyle        "hiddenInset"
                     :trafficLightPosition {:x 16 :y 16}
                     :autoHideMenuBar      (not mac?)
                     :show                 false
                     :webPreferences
                     {:plugins                 true        ; pdf
                      :nodeIntegration         false
                      :nodeIntegrationInWorker false
                      :nativeWindowOpen        true
                      :sandbox                 false
                      :webSecurity             (not dev?)
                      :contextIsolation        true
                       ;; Remove OverlayScrollbars and transition `.scrollbar-spacing`
                       ;; to use `scollbar-gutter` after the feature is implemented in browsers.
                      :enableBlinkFeatures     'OverlayScrollbars'
                      :preload                 (node-path/join js/__dirname "js/preload.js")}}

                     (seq opts)
                     (merge opts)

                     linux?
                     (assoc :icon (node-path/join js/__dirname "icons/logseq.png"))

                     (= :native rounding-mode)
                     (assoc :hasShadow true
                            :roundedCorners true))
         win       (BrowserWindow. (clj->js win-opts))]
     (aset win "__lsCsdRoundingMode" (name rounding-mode))
     (spell-check/apply-window-spellcheck! win initial-spell-check-enabled?)
     (.onBeforeSendHeaders (.. session -defaultSession -webRequest)
                           (clj->js {:urls (array "*://*.youtube.com/*")})
                           (fn [^js details callback]
                             (let [requestHeaders (.-requestHeaders details)
                                   headers (-> (bean/->clj requestHeaders)
                                               (dissoc :Cookie :cookie)
                                               (assoc :Referrer-Policy "strict-origin-when-cross-origin"
                                                      :referer "https://logseq.com"))]
                               (callback (bean/->js
                                          {:cancel         false
                                           :requestHeaders headers})))))
     ;; Keep spellcheck disabled until ready-to-show on Linux to avoid the
     ;; Electron 40+ cached dictionary initialization race (#50327).
     (window-show/show-once! win
                             #(spell-check/apply-window-spellcheck! win ready-spell-check-enabled?))
     (.loadURL win url)
     ;;(when dev? (.. win -webContents (openDevTools)))
     win)))

(defn get-all-windows
  []
  (.getAllWindows BrowserWindow))

(defn note-desktop-env!
  [env]
  (swap! *desktop-env-req-seq inc)
  (reset! *last-desktop-env env)
  env)

(defn broadcast-desktop-env-update!
  ([]
   (when linux?
     (broadcast-desktop-env-update! desktop-env/<detect-desktop-env! get-all-windows)))
  ([detect-fn get-windows-fn]
   (let [req-id (swap! *desktop-env-req-seq inc)]
     (-> (p/let [env (detect-fn)]
           (when (and (= req-id @*desktop-env-req-seq)
                      (not= env @*last-desktop-env))
             (reset! *last-desktop-env env)
             (let [payload (clj->js env)]
               (doseq [^js w (get-windows-fn)]
                 (when (and w (not (.isDestroyed w)))
                   (.send (.-webContents w) "desktop-env-updated" payload))))))
         (p/catch (fn [_] nil))))))

(defn cancel-desktop-env-refresh!
  []
  (when-let [t @*desktop-env-refresh-timer]
    (js/clearTimeout t)
    (reset! *desktop-env-refresh-timer nil))
  nil)

(defn schedule-desktop-env-refresh!
  []
  (when linux?
    (cancel-desktop-env-refresh!)
    (reset! *desktop-env-refresh-timer
            (js/setTimeout
             (fn []
               (reset! *desktop-env-refresh-timer nil)
               (broadcast-desktop-env-update!))
             250))))

(defn destroy-window!
  [^js win]
  (.destroy win))

(defn close-handler
  [^js win e]
  (.preventDefault e)
  (db-worker/release-window! (.-id win))
  (state/close-window! win)
  (let [web-contents (. win -webContents)]
    (.send web-contents "persist-zoom-level" (.getZoomLevel web-contents)))
  (destroy-window! win))

(defn on-close-actions!
  ;; TODO merge with the on close in core
  [^js win]
  (.on win "close" (fn [e] (close-handler win e))))

(defn switch-to-window!
  [^js win]
  (when (.isMinimized ^object win)
    (.restore win))
  ;; Ref: https://github.com/electron/electron/issues/8734
  (.setVisibleOnAllWorkspaces win true)
  (.focus win)
  (.setVisibleOnAllWorkspaces win false))

(defn get-graph-all-windows
  [graph-path] ;; graph-path == dir
  (->> (group-by second (:window/graph @state/state))
       (#(get % graph-path))
       (map first)))

(defn graph-has-other-windows? [win dir]
  (let [windows (get-graph-all-windows dir)]
        ;; windows (filter #(.isVisible %) windows) ;; for mac .hide windows. such windows should also included
    (boolean (some (fn [^js window] (and (not (.isDestroyed window))
                                         (not= (.-id win) (.-id window))))
                   windows))))

(defn- open-default-app!
  [url default-open]
  (let [URL (.-URL URL)
        parsed-url (try (URL. url) (catch :default _ nil))]
    (when parsed-url
      (if (contains? #{"https:" "http:" "mailto:"} (.-protocol parsed-url))
        (.openExternal shell url)
        (when-let [^js res (and (fn? default-open)
                                (.showMessageBoxSync dialog
                                                     #js {:type "warning"
                                                          :message (t :electron/link-open-confirm url)
                                                          :defaultId 1
                                                          :cancelId 0
                                                          :buttons #js [(t :electron/cancel) (t :electron/ok)]}))]
          (when (= res 1)
            (default-open url)))))))

(defn setup-window-listeners!
  [^js win]
  (when win
    (let [web-contents (. win -webContents)
          open-external!
          (fn [url]
            (let [url (if (string/starts-with? url "file:")
                        (utils/safe-decode-uri-component url) url)
                  url (if-not win32? (string/replace url "file://" "") url)]
              (logger/info "new-window" url)
              (if (string/includes?
                   (.normalize node-path url)
                   (.join node-path (. app getAppPath) "index.html"))
                (logger/info "pass-window" url)
                (open-default-app! url open))))

          will-navigate-handler
          (fn [e url]
            (.preventDefault e)
            (open-default-app! url open))

          context-menu-handler
          (context-menu/setup-context-menu! win)

          focus-handler
          (fn []
            (when-not (.isDestroyed win)
              (.send web-contents "window-focus" true)
              (schedule-desktop-env-refresh!)))

          blur-handler
          (fn []
            (when-not (.isDestroyed win)
              (.send web-contents "window-focus" false)))

          native-theme-handler
          (fn []
            (when (and (not (.isDestroyed win))
                       (= "system" (.-themeSource nativeTheme)))
              (.send web-contents "native-theme-updated" (.-shouldUseDarkColors nativeTheme))))

          native-theme-unsubscribed? (atom false)
          unsubscribe-native-theme!
          (fn []
            (when (compare-and-set! native-theme-unsubscribed? false true)
              (.off nativeTheme "updated" native-theme-handler)))

          window-open-handler
          (fn [^js details]
            (let [url         (.-url details)
                  fullscreen? (.isFullScreen win)
                  features    (string/split (.-features details) ",")
                  features    (when (seq features)
                                (reduce (fn [a b]
                                          (let [[k v] (string/split b "=")]
                                            (if (string? v)
                                              (assoc a (keyword k) (parse-long (string/trim v)))
                                              a))) {} features))]
              (-> (if (= url "about:blank")
                    (merge {:action "allow"
                            :overrideBrowserWindowOptions
                            {:frame true
                             :titleBarStyle "default"
                             :trafficLightPosition {:x 16 :y 16}
                             :autoHideMenuBar (not mac?)
                             :fullscreenable (not fullscreen?)
                             :webPreferences
                             {:plugins true
                              :nodeIntegration false
                              :webSecurity (not dev?)
                              :preload (node-path/join js/__dirname "js/preload.js")
                              :nativeWindowOpen true}}}
                           features)
                    (do (open-external! url) {:action "deny"}))
                  (bean/->js))))]

      (doto web-contents
        (.on "will-navigate" will-navigate-handler)
        (.on "did-start-navigation" #(.send web-contents "persist-zoom-level" (.getZoomLevel web-contents)))
        (.on "page-title-updated" #(.send web-contents "restore-zoom-level"))
        (.setWindowOpenHandler window-open-handler))

      (doto win
        (.on "enter-full-screen" #(.send web-contents "full-screen" "enter"))
        (.on "leave-full-screen" #(.send web-contents "full-screen" "leave"))
        (.on "maximize" #(.send web-contents "maximize" true))
        (.on "unmaximize" #(.send web-contents "maximize" false))
        (.on "focus" focus-handler)
        (.on "blur" blur-handler)
        (.once "closed" unsubscribe-native-theme!))

      (.on nativeTheme "updated" native-theme-handler)

      ;; clear
      (fn []
        (doto web-contents
          (.off "context-menu" context-menu-handler)
          (.off "will-navigate" will-navigate-handler))

        (unsubscribe-native-theme!)

        (doto win
          (.off "enter-full-screen")
          (.off "leave-full-screen")
          (.off "focus" focus-handler)
          (.off "blur" blur-handler)
          (.off "closed" unsubscribe-native-theme!))))
    #()))
