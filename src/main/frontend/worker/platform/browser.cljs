(ns frontend.worker.platform.browser
  "Browser platform adapter for db-worker."
  (:require [frontend.common.idb :as idb]
            ["@sqlite.org/sqlite-wasm" :default sqlite3InitModule]
            ["comlink" :as Comlink]
            [clojure.string :as string]
            [frontend.common.file.opfs :as opfs]
            [frontend.worker-common.util :as worker-util]
            [lambdaisland.glogi :as log]
            [logseq.common.config :as common-config]
            [logseq.common.path :as path]
            [promesa.core :as p]))

(defn- iter->vec
  [iter']
  (when iter'
    (p/loop [acc []]
      (p/let [elem (.next iter')]
        (if (.-done elem)
          acc
          (p/recur (conj acc (.-value elem))))))))

(defn- list-graphs
  []
  (let [dir? #(= (.-kind %) "directory")
        db-dir-prefix ".logseq-pool-"]
    (p/let [^js root (.getDirectory js/navigator.storage)
            values-iter (when (dir? root) (.values root))
            values (when values-iter (iter->vec values-iter))
            current-dir-dirs (filter dir? values)
            db-dirs (filter (fn [file]
                              (string/starts-with? (.-name file) db-dir-prefix))
                            current-dir-dirs)
            graph-names (map (fn [dir]
                               (-> (.-name dir)
                                   (string/replace-first ".logseq-pool-" "")
                                   ;; TODO: DRY
                                   (string/replace "+3A+" ":")
                                   (string/replace "++" "/")))
                             db-dirs)]
      (log/info :db-dirs (map #(.-name %) db-dirs) :all-dirs (map #(.-name %) current-dir-dirs))
      (vec graph-names))))

(defn- db-exists?
  [graph]
  (->
   (p/let [^js root (.getDirectory js/navigator.storage)
           _dir-handle (.getDirectoryHandle root (str "." (worker-util/get-pool-name graph)))]
     true)
    (p/catch
    (fn [_e]                         ; not found
      false))))

(defn- kv-get
  [k]
  (idb/get-item k))

(defn- kv-set!
  [k value]
  (idb/set-item! k value))

(defn- save-secret-text!
  [key text]
  (kv-set! key text))

(defn- read-secret-text
  [key]
  (kv-get key))

(defn- delete-secret-text!
  [key]
  (kv-set! key nil))

(defn- access-handle-busy?
  "True for the error OPFS gives when another context (the worker of the page before a reload) still holds a
  file's sync access handle."
  [e]
  (boolean
   (some (fn [^js x]
           (and (= "NoModificationAllowedError" (some-> x .-name))
                ;; Chrome: "Access Handles cannot be created if there is another open Access Handle or Writable
                ;; stream associated with the same file."
                (string/includes? (str (some-> x .-message)) "Access Handle")))
         [e (some-> e .-cause)])))

;; up to 80 attempts 250 ms apart (20 s): on a loaded machine the old page's worker can hold the handles for
;; several seconds after a reload
(defonce *opfs-pool-install-retry (atom {:attempts 80 :delay-ms 250}))

(defn- install-opfs-pool
  "A reload starts the new page's worker while the old page's worker may still hold the pool's sync access
  handles; installOpfsSAHPoolVfs then fails, and caches that failure unless forceReinitIfPreviouslyFailed is
  set. Retry while the handles are busy, see *opfs-pool-install-retry."
  ([sqlite pool-name]
   (install-opfs-pool sqlite pool-name 0))
  ([sqlite pool-name attempt]
   (-> (.installOpfsSAHPoolVfs ^js sqlite #js {:name pool-name
                                               :initialCapacity 20
                                               :forceReinitIfPreviouslyFailed (pos? attempt)})
       (p/catch (fn [e]
                  (if (and (< (inc attempt) (:attempts @*opfs-pool-install-retry)) (access-handle-busy? e))
                    (p/let [_ (p/delay (:delay-ms @*opfs-pool-install-retry))]
                      (install-opfs-pool sqlite pool-name (inc attempt)))
                    (p/rejected e)))))))

(defn- install-temp-pool
  [sqlite _pool-name]
  (install-opfs-pool sqlite (str "logseq-sync-" (random-uuid))))

(defn- export-file
  [pool path]
  (.exportFile ^js pool path))

(defn- import-db
  [pool path data]
  (.importDb ^js pool path data))

(defn- remove-vfs!
  [pool]
  (when pool
    (.removeVfs ^js pool)))

(defn- read-text!
  [path]
  (opfs/<read-text! path))

(defn- write-text!
  [path text]
  (opfs/<write-text! path text))

(defn- browser-pfs
  []
  (or (some-> js/globalThis .-window .-pfs)
      (some-> js/globalThis .-pfs)
      (throw (ex-info "browser pfs is not available" {}))))

(defn- graph-assets-dir
  [repo]
  (when-let [graph-name (some-> repo common-config/strip-leading-db-version-prefix)]
    (path/url-to-path
     (path/path-join (str "memory:///" graph-name)
                     common-config/local-assets-dir))))

(defn- ensure-pfs-dir!
  [^js pfs dir]
  (cond
    (or (nil? dir) (= "" dir) (= "/" dir) (= "." dir))
    (p/resolved nil)

    :else
    (-> (.stat pfs dir)
        (p/then (constantly nil))
        (p/catch
         (fn [_]
           (p/do!
            (ensure-pfs-dir! pfs (path/parent dir))
            (.mkdir pfs dir)))))))

(defn- asset-path
  [repo file-name]
  (if-let [assets-dir (graph-assets-dir repo)]
    (path/path-join assets-dir file-name)
    (throw (ex-info "missing repo for browser asset path"
                    {:repo repo
                     :file-name file-name}))))

(defn- asset-read-bytes!
  [repo file-name]
  (when-let [^js bfs (browser-pfs)]
    (.readFile bfs (asset-path repo file-name))))

(defn- asset-write-bytes!
  [repo file-name payload]
  (let [^js pfs (browser-pfs)
        file-path (asset-path repo file-name)]
    (p/do!
     (ensure-pfs-dir! pfs (path/parent file-path))
     (.writeFile pfs file-path payload))))

(defn- asset-stat
  [repo file-name]
  (let [^js pfs (browser-pfs)]
    (-> (.stat pfs (asset-path repo file-name))
        (p/then (fn [^js stat]
                  {:size (.-size stat)
                   :type (.-type stat)}))
        (p/catch (constantly nil)))))

(defn- asset-delete!
  [repo file-name]
  (let [^js pfs (browser-pfs)]
    (-> (.unlink pfs (asset-path repo file-name))
        (p/catch (constantly nil)))))

(defn- unsupported-mirror-storage!
  [& _args]
  (throw (ex-info "Markdown mirror storage is not supported in browser workers"
                  {:platform :browser
                   :feature :markdown-mirror})))

(defn- websocket-connect
  [url]
  (js/WebSocket. url))

(defn- init-sqlite!
  []
  (sqlite3InitModule (clj->js {:print #(log/info :init-sqlite-module! %)
                               :printErr #(log/error :init-sqlite-module! %)})))

(defn- open-sqlite-db
  [{:keys [sqlite pool path mode]}]
  (if pool
    (new (.-OpfsSAHPoolDb ^js pool) path)
    (let [^js DB (.-DB ^js (.-oo1 ^js sqlite))]
      (new DB path (or mode "c")))))

(defn- search-param-true?
  [k]
  (let [value (.get (js/URLSearchParams. (.-search js/location)) k)]
    (or (= value "true")
        (= value "1"))))

(defn- owner-source
  []
  (cond
    (search-param-true? "capacitor") :capacitor
    (search-param-true? "electron") :electron
    :else :browser))

(defn browser-platform
  []
  {:env {:publishing? (string/includes? (.. js/location -href) "publishing=true")
         :runtime :browser
         :owner-source (owner-source)}
   :storage {:install-opfs-pool install-opfs-pool
             :install-temp-pool install-temp-pool
             :list-graphs list-graphs
             :db-exists? db-exists?
             :resolve-db-path (fn [_repo _pool path] path)
             :export-file export-file
             :import-db import-db
             :remove-vfs! remove-vfs!
             :read-text! read-text!
             :write-text! write-text!
             :write-text-atomic! unsupported-mirror-storage!
             :delete-file! unsupported-mirror-storage!
             :mirror-read-text! unsupported-mirror-storage!
             :asset-read-bytes! asset-read-bytes!
             :asset-write-bytes! asset-write-bytes!
             :asset-stat asset-stat
             :asset-delete! asset-delete!
             :transfer (fn [data transferables]
                         (Comlink/transfer data transferables))}
   :kv {:get kv-get
        :set! kv-set!}
   :broadcast {:post-message! worker-util/post-message}
   :websocket {:connect websocket-connect}
   :sqlite {:init! init-sqlite!
            :open-db open-sqlite-db
            :close-db (fn [db] (.close db))
            :exec (fn [db sql-or-opts] (.exec db sql-or-opts))
            :transaction (fn [db f] (.transaction db f))}
   :crypto {:save-secret-text! save-secret-text!
            :read-secret-text read-secret-text
            :delete-secret-text! delete-secret-text!}
   :timers {:set-interval! (fn [f ms] (js/setInterval f ms))}})
