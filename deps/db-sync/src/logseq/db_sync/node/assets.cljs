(ns logseq.db-sync.node.assets
  (:require ["fs" :as fs]
            ["path" :as node-path]
            ["node:stream" :refer [Readable]]
            ["node:stream/promises" :refer [pipeline]]
            [logseq.common.config :as common-config]
            [promesa.core :as p]))

(def max-asset-size common-config/max-asset-size)
(def encrypted-asset-size common-config/encrypted-asset-size)

(defn- max-stored-asset-size []
  (encrypted-asset-size max-asset-size))

(defn- ensure-dir! [dir]
  (.mkdirSync fs dir #js {:recursive true}))

(defn- meta-path [path]
  (str path ".meta.json"))

(defn- read-meta [path]
  (p/let [content (.readFile (.-promises fs) path "utf8")]
    (js/JSON.parse content)))

(defn- write-meta! [path meta]
  (.writeFile (.-promises fs) path (js/JSON.stringify meta) "utf8"))

(defn- normalize-bytes [data]
  (cond
    (instance? js/Uint8Array data) data
    (instance? js/ArrayBuffer data) (js/Uint8Array. data)
    :else (js/Uint8Array. data)))

(defn- write-body! [file-path body]
  (let [staging-path (str file-path ".upload-" (random-uuid))]
    (-> (p/let [_ (if (instance? js/ReadableStream body)
                    (pipeline (.fromWeb Readable body)
                              (.createWriteStream fs staging-path
                                                  #js {:fd (.openSync fs staging-path "wx")}))
                    (.writeFile (.-promises fs) staging-path (normalize-bytes body)))
                _ (.rename (.-promises fs) staging-path file-path)]
          nil)
        (p/catch (fn [error]
                   (p/let [_ (.rm (.-promises fs) staging-path #js {:force true})]
                     (throw error)))))))

(defn- <open-get [file-path]
  (p/let [^js fh (.open (.-promises fs) file-path "r")]
    (-> (p/let [^js stat (.stat fh)
                size (.-size stat)
                _ (when (> size (max-stored-asset-size))
                    (throw (ex-info "asset too large" {:size size})))]
          {:fh fh :size size})
        (p/catch (fn [error]
                   (p/let [_ (p/catch (.close fh) (fn [_] nil))]
                     (throw error)))))))

(defn make-bucket [base-dir]
  (ensure-dir! base-dir)
  #js {:get (fn [key]
              (let [file-path (node-path/join base-dir key)
                    meta-file (meta-path file-path)]
                (p/catch
                 (p/let [{:keys [fh size]} (<open-get file-path)]
                   (-> (p/let [meta (p/catch (read-meta meta-file) (fn [_] #js {}))
                               stream (.createReadStream ^js fh)]
                         #js {:body (.toWeb Readable stream)
                              :size size
                              :httpMetadata #js {:contentType (aget meta "contentType")
                                                 :contentEncoding (aget meta "contentEncoding")
                                                 :cacheControl (aget meta "cacheControl")}
                              :customMetadata (aget meta "customMetadata")})
                       (p/catch (fn [error]
                                  (p/let [_ (p/catch (.close fh) (fn [_] nil))]
                                    (throw error))))))
                 (fn [_] nil))))
       :put (fn [key body opts]
              (let [file-path (node-path/join base-dir key)
                    meta-file (meta-path file-path)
                    dir (node-path/dirname file-path)
                    metadata (or (aget opts "httpMetadata") #js {})
                    custom (or (aget opts "customMetadata") #js {})]
                (ensure-dir! dir)
                (p/let [_ (write-body! file-path body)
                        _ (write-meta! meta-file #js {:contentType (aget metadata "contentType")
                                                      :contentEncoding (aget metadata "contentEncoding")
                                                      :cacheControl (aget metadata "cacheControl")
                                                      :customMetadata custom})]
                  #js {:ok true})))
       :delete (fn [key]
                 (let [file-path (node-path/join base-dir key)
                       meta-file (meta-path file-path)]
                   (-> (p/let [_ (.rm (.-promises fs) file-path #js {:force true})
                               _ (.rm (.-promises fs) meta-file #js {:force true})]
                         #js {:ok true})
                       (p/catch (fn [error]
                                  ;; An escaped alias may exceed the filesystem's
                                  ;; filename limit even when the raw name fits.
                                  (if (= "ENAMETOOLONG" (.-code error))
                                    #js {:ok true}
                                    (throw error)))))))})
