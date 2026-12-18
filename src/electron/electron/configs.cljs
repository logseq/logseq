(ns electron.configs
  (:require ["electron" :refer [^js app] :as electron]
            ["fs-extra" :as ^js fs]
            ["path" :as ^js node-path]
            [cljs.reader :as reader]
            [electron.logger :as logger]
            [logseq.common.graph-registry :as graph-registry]))

;; FIXME: move configs.edn to where it should be
(defonce dot-root (.join node-path (.getPath app "home") ".logseq"))
(defonce cfg-root (.getPath app "userData"))
(defonce cfg-path (.join node-path cfg-root "configs.edn"))

(defn graph-registry-path
  []
  (.join node-path dot-root "graphs.edn"))

(defn- read-cfg
  []
  (.ensureFileSync fs cfg-path)
  (let [body (.readFileSync fs cfg-path "utf8")]
    (if (seq body) (reader/read-string body) {})))

(defn get-config
  []
  (try
    (read-cfg)
    (catch :default e
      (logger/error :cfg-error e))))

(defn set-items!
  "Replace the file once so related preferences are committed together."
  [items]
  (let [cfg (merge (read-cfg) items)
        tmp (str cfg-path "." (random-uuid) ".tmp")]
    (try
      (.writeFileSync fs tmp (pr-str cfg) #js {:mode 8r600})
      (.renameSync fs tmp cfg-path)
      cfg
      (catch :default e
        (.rmSync fs tmp #js {:force true})
        (throw e)))))

(defn set-item!
  [k v]
  (set-items! {k v}))

(defn get-item
  [k]
  (when k (get (get-config) k)))

(defn semantic-search-enabled?
  []
  (true? (get-item :feature/enable-semantic-search?)))

(defn- read-edn-file
  [path]
  (try
    (.ensureFileSync fs path)
    (let [body (.toString (.readFileSync fs path))]
      (if (seq body) (reader/read-string body) []))
    (catch :default e
      (logger/error :graph-registry-read-error e)
      [])))

(defn read-graph-registry
  []
  (read-edn-file (graph-registry-path)))

(defn write-graph-registry!
  [registry]
  (try
    (.ensureDirSync fs dot-root)
    (.writeFileSync fs (graph-registry-path) (pr-str (vec registry)))
    (vec registry)
    (catch :default e
      (logger/error :graph-registry-write-error e)
      nil)))

(defn upsert-graph-registry-entry!
  [entry]
  (let [registry (read-graph-registry)
        registry' (graph-registry/upsert-entry registry entry)]
    (write-graph-registry! registry')))
