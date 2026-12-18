(ns ^:no-doc frontend.handler.export
  (:require ["/frontend/utils" :as utils]
            [clojure.string :as string]
            [electron.ipc :as ipc]
            [frontend.config :as config]
            [frontend.context.i18n :refer [t]]
            [frontend.extensions.zip :as zip]
            [frontend.fs :as fs]
            [frontend.handler.assets :as assets-handler]
            [frontend.handler.export.common :as export-common-handler]
            [frontend.handler.notification :as notification]
            [frontend.common.idb :as idb]
            [frontend.persist-db :as persist-db]
            [frontend.state :as state]
            [frontend.util :as util]
            [goog.dom :as gdom]
            [lambdaisland.glogi :as log]
            [logseq.db :as ldb]
            [logseq.db.common.sqlite :as common-sqlite]
            [logseq.common.path :as path]
            [promesa.core :as p]))

(defn- publishing-export-options
  [repo]
  {:repo repo
   :app-state (assoc (select-keys (state/get-state)
                                  [:ui/theme
                                   :ui/sidebar-collapsed-blocks])
                     :git/current-repo repo)
   :repo-config (get-in (state/get-state) [:config repo])})

(defn download-repo-as-html!
  "download public pages as html"
  [repo]
  (p/let [{:keys [asset-filenames html]}
          (state/<invoke-db-worker :thread-api/build-publishing-html repo (publishing-export-options repo))]
    (when html
      (let [html-str (str "data:text/html;charset=UTF-8,"
                          (js/encodeURIComponent html))]
        (if (util/electron?)
          (js/window.apis.exportPublishAssets
           html
           (config/get-repo-dir repo)
           (clj->js asset-filenames)
           (util/mocked-open-dir-path))

          (when-let [anchor (gdom/getElement "download-as-html")]
            (.setAttribute anchor "href" html-str)
            (.setAttribute anchor "download" "index.html")
            (.click anchor)))))))

(defn- file-name [repo extension]
  (-> repo
      (string/replace #"^[/\\]+" "")
      (string/replace #"[/:\\]" "_")
      (str "_" (quot (util/time-ms) 1000))
      (str "." (string/lower-case (name extension)))))

(defn- normalize-zip-entry
  [[filename data]]
  (try
    [filename (assets-handler/->uint8 data)]
    (catch :default e
      (throw (ex-info "unsupported zip entry payload"
                      (assoc (or (ex-data e) {})
                             :filename filename)
                      e)))))

(defn- <export-db-binary-for-zip
  [repo]
  (if (util/electron?)
    (state/<invoke-db-worker :thread-api/export-db-binary repo)
    (persist-db/<export-db repo {:return-data? true})))

(def ^:private graph-backup-folder-key :logseq.kv/graph-backup-folder)

(defn- <get-key-value
  [repo key]
  (state/<invoke-db-worker :thread-api/get-key-value repo key))

(defn- <export-zipfile-to-desktop!
  [repo ^js zipfile]
  (let [repo-name (common-sqlite/sanitize-db-name repo)
        export-dir (path/path-join (config/get-repo-dir repo) "export")
        export-path (path/path-join export-dir (file-name repo-name "zip"))]
    (p/let [content (.arrayBuffer zipfile)
            _ (fs/mkdir-if-not-exists export-dir)
            _ (js/window.apis.writeFileBytes export-path content)]
      export-path)))

(defn db-based-export-repo-as-zip!
  [repo]
  (state/pub-event! [:dialog/export-zip (t :export/preparing-zip)])
  (-> (p/let [db-data (<export-db-binary-for-zip repo)
              filename "db.sqlite"
              repo-name (common-sqlite/sanitize-db-name repo)
              _ (state/set-state! :graph/exporting-state {:total 100
                                                          :current-idx 20
                                                          :current-page (t :export/collecting-assets)
                                                          :label (t :export/exporting)})
              assets (assets-handler/<get-all-assets)
              files (map normalize-zip-entry
                         (cons [filename db-data] assets))
              _ (state/set-state! :graph/exporting-state {:total 100
                                                          :current-idx 40
                                                          :current-page (t :export/creating-zip)
                                                          :label (t :export/exporting)})
              zipfile (zip/make-zip repo-name files repo
                                    {:compression "STORE"
                                     :progress-fn (fn [percent]
                                                    (let [scaled (+ 40 (* 0.6 percent))]
                                                      (state/set-state! :graph/exporting-state
                                                                        {:total 100
                                                                         :current-idx (js/Math.round scaled)
                                                                         :current-page (t :export/creating-zip)
                                                                         :label (t :export/exporting)})))})]
        (state/set-state! :graph/exporting-state {:total 100
                                                  :current-idx 100
                                                  :current-page (t :export/finalizing)
                                                  :label (t :export/exporting)})
        (if (util/electron?)
          (p/let [export-path (<export-zipfile-to-desktop! repo zipfile)]
            (notification/show! (t :export/zip-exported export-path) :success false))
          (when-let [anchor (gdom/getElement "download-as-zip")]
            (.setAttribute anchor "href" (js/window.URL.createObjectURL zipfile))
            (.setAttribute anchor "download" (.-name zipfile))
            (.click anchor))))
      (p/catch (fn [error]
                 (js/console.error error)
                 (notification/show! (t :export/zip-error) :error)))
      (p/finally (fn []
                   (state/pub-event! [:dialog/close-export-zip])))))

(defn export-repo-as-zip!
  [repo]
  (db-based-export-repo-as-zip! repo))

(defn export-repo-as-debug-transit!
  [repo]
  (p/let [result (export-common-handler/<get-debug-datoms repo)
          filename (file-name (str repo "-debug-datoms") :transit)
          data-str (str "data:text/transit;charset=utf-8,"
                        (js/encodeURIComponent (ldb/write-transit-str result)))]
    (when-let [anchor (gdom/getElement "download-as-transit-debug")]
      (.setAttribute anchor "href" data-str)
      (.setAttribute anchor "download" filename)
      (.click anchor))))

(defn export-repo-as-sqlite-db!
  [repo]
  (let [filename (file-name repo "sqlite")]
    (->
     (if (util/electron?)
       (p/let [result (ipc/ipc :db-export-as repo filename)
               path (or (:path result) (some-> result .-path))]
         (when path
           (notification/show! (t :export/sqlite-db-exported path) :success false)))
       (p/let [data (persist-db/<export-db repo {:return-data? true})]
         (if (fn? (.-showSaveFilePicker js/window))
           (p/let [handle (.showSaveFilePicker
                           js/window
                           #js {:suggestedName filename
                                :types #js [#js {:description "SQLite"
                                                 :accept #js {"application/vnd.sqlite3" #js [".sqlite"]}}]})
                   writable (.createWritable handle)
                   _ (.write writable data)]
             (.close writable))
           (let [url (js/URL.createObjectURL (js/Blob. #js [data]))]
             (when-let [anchor (gdom/getElement "download-as-sqlite-db")]
               (.setAttribute anchor "href" url)
               (.setAttribute anchor "download" filename)
               (.click anchor))))))
     (p/catch (fn [error]
                (when-not (= "AbortError" (.-name error))
                  (js/console.error error)))))))

;;;;;;;;;;;;;;;;;;;;;;;;;
;; Export to roam json ;;
;;;;;;;;;;;;;;;;;;;;;;;;;

;; https://roamresearch.com/#/app/help/page/Nxz8u0vXU
;; export to roam json according to above spec
(comment
  (defn- <roam-data [repo]
    (p/let [pages (export-common-handler/<get-all-pages repo)]
      (let [non-empty-pages (remove #(empty? (:block/children %)) pages)]
        (roam-export/traverse
         [:page/title
          :block/string
          :block/uid
          :block/children]
         non-empty-pages))))

  (defn export-repo-as-roam-json!
    [repo]
    (p/let [data (<roam-data repo)
            json-str (-> data
                         bean/->js
                         js/JSON.stringify)
            data-str (str "data:text/json;charset=utf-8,"
                          (js/encodeURIComponent json-str))]
      (when-let [anchor (gdom/getElement "download-as-roam-json")]
        (.setAttribute anchor "href" data-str)
        (.setAttribute anchor "download" (file-name (str repo "_roam") :json))
        (.click anchor)))))

(defn- <truncate-old-versioned-files!
  "reserve the latest 12 version files"
  [^js backups-handle]
  (p/let [files (utils/getFiles backups-handle false)
          version-names (keep (fn [^js file]
                                (re-matches #"\d+\.db\.sqlite" (.-name file)))
                              files)
          old-version-names (drop 12 (reverse (sort version-names)))]
    (p/doseq [version-name old-version-names]
      (.removeEntry backups-handle version-name))))

(defn- repo->base64
  [repo]
  (let [payload (.encode (js/TextEncoder.) repo)]
    (js/btoa (.join (js/Array.from payload (fn [b] (js/String.fromCharCode b))) ""))))

(defn- legacy-repo-handle-key
  [repo folder-name]
  (try
    (str "handle/" (js/btoa repo) "/" folder-name)
    (catch :default _ nil)))

(defn repo-handle-key
  [repo folder-name]
  (str "handle/" (repo->base64 repo) "/" folder-name))

(defn- <get-backup-handle
  [repo backup-folder]
  (let [primary-key (repo-handle-key repo backup-folder)
        legacy-key (legacy-repo-handle-key repo backup-folder)]
    (p/let [handle (idb/get-item primary-key)]
      (if (and (nil? handle) legacy-key)
        (p/let [legacy-handle (idb/get-item legacy-key)]
          (when legacy-handle
            (idb/set-item! primary-key legacy-handle))
          legacy-handle)
        handle))))

(defn choose-backup-folder
  [repo]
  (p/let [result (utils/openDirectory #js {:mode "readwrite"})
          handle (first result)
          folder-name (.-name handle)
          _ (idb/set-item!
             (repo-handle-key repo folder-name) handle)
          _ (state/<invoke-db-worker :thread-api/transact
                                     repo
                                     [(ldb/kv graph-backup-folder-key folder-name)]
                                     nil
                                     nil)]
    (js/console.dir handle)
    [folder-name handle]))

(defn- web-backup-db-graph
  [repo]
  (when (and repo (= repo (state/get-current-repo)))
    (p/let [backup-folder (<get-key-value repo graph-backup-folder-key)]
      (when backup-folder
        ;; ensure file handle exists
        ;; ask user to choose a folder again when access expires
        (p/let [handle (try
                         (<get-backup-handle repo backup-folder)
                         (catch :default _e
                           (throw (ex-info "Backup file handle no longer exists" {:repo repo}))))
                [_folder handle] (when handle
                                   (try
                                     (utils/verifyPermission handle true)
                                     [backup-folder handle]
                                     (catch :default e
                                       (js/console.error e)
                                       (choose-backup-folder repo))))
                repo-name (common-sqlite/sanitize-db-name repo)]
          (if handle
            (->
             (p/let [graph-dir-handle (.getDirectoryHandle handle repo-name #js {:create true})
                     backups-handle (.getDirectoryHandle graph-dir-handle "backups" #js {:create true})
                     backup-handle ^js (.getFileHandle graph-dir-handle "db.sqlite" #js {:create true})
                     file ^js (.getFile backup-handle)
                     file-content (.text file)
                     data (persist-db/<export-db repo {:return-data? true})
                     decoded-content (.decode (js/TextDecoder.) data)]
               (if (= file-content decoded-content)
                 (do
                   (println "Graph has not been updated since last export.")
                   :graph-not-changed)
                 (p/do!
                  (when (> (.-size file) 0)
                    (.move backup-handle backups-handle (str (util/time-ms) ".db.sqlite")))
                  (p/let [new-backup-handle ^js (.getFileHandle graph-dir-handle "db.sqlite" #js {:create true})]
                    (utils/writeFile new-backup-handle data))
                  (-> (<truncate-old-versioned-files! backups-handle)
                      (p/catch (fn [error]
                                 (log/warn :event :db-backup-prune-failed :graph repo :error error))))
                  (println "Successfully created a backup for" repo-name "at" (str (js/Date.)) ".")
                  true)))
             (p/catch (fn [error]
                        (js/console.error error))))
            (p/do!
              ;; handle cleared
             (notification/show! (t :export/db-backup-error) :error)
             false)))))))

(defn backup-db-graph
  [repo]
  (when util/web-platform?
    (web-backup-db-graph repo)))

(defonce *backup-interval (atom nil))
(defn cancel-db-backup!
  []
  (when-let [i @*backup-interval]
    (js/clearInterval i)))

(defn auto-db-backup!
  [repo]
  (when (and
         util/web-platform?
         (not (util/capacitor?)))
    (p/let [backup-folder (<get-key-value repo graph-backup-folder-key)]
      (when backup-folder
        (cancel-db-backup!)

        ;; run backup every hour
        (let [interval (js/setInterval #(backup-db-graph repo)
                                       (* 1 60 60 1000))]
          (reset! *backup-interval interval))))))
