(ns logseq.db-sync.platform.node
  (:require [clojure.string :as string]
            [lambdaisland.glogi :as log]
            [logseq.db-sync.platform.core :as core]
            [promesa.core :as p]))

(defn- headers->object [headers]
  (let [out (js-obj)]
    (.forEach headers (fn [value key] (aset out key value)))
    out))

(defn- header-value [node-headers key]
  (let [value (aget node-headers key)]
    (cond
      (string? value) value
      (array? value) (aget value 0)
      :else nil)))

(defn- forwarded-proto
  "Original client scheme from a reverse proxy. The left-most value is the one
  the client used; later values are appended by downstream proxies."
  [node-headers]
  (when-let [value (header-value node-headers "x-forwarded-proto")]
    (let [proto (-> value
                    (string/split #",")
                    first
                    string/trim
                    string/lower-case)]
      (when (contains? #{"http" "https"} proto)
        proto))))

(defn request-from-node
  [^js req {:keys [scheme host]}]
  (let [headers (js/Headers.)
        node-headers (.-headers req)
        header-keys (js/Object.keys node-headers)
        _ (doseq [k header-keys]
            (let [value (aget node-headers k)]
              (when (some? value)
                (.set headers (string/lower-case k) value))))
        method (or (.-method req) "GET")
        host (or host (header-value node-headers "host") "localhost")
        scheme (or scheme (forwarded-proto node-headers) "http")
        url (str scheme "://" host (.-url req))
        init #js {:method method
                  :headers headers}]
    (when-not (or (= method "GET") (= method "HEAD"))
      (aset init "body" req)
      (aset init "duplex" "half"))
    (core/request url init)))

(defn send-response!
  [^js res ^js response]
  (let [headers (headers->object (.-headers response))
        status (.-status response)]
    (.writeHead res status headers)
    (if-let [body (.-body response)]
      (let [^js stream (try
                         (let [Readable (.-Readable (js/require "stream"))]
                           (when (and Readable (.-fromWeb Readable))
                             (.fromWeb Readable body)))
                         (catch :default _ nil))]
        (if stream
          (do
            (let [pipeline (.-pipeline (js/require "stream"))]
              (pipeline stream res
                        (fn [^js error]
                          (when (and error (not= "ERR_STREAM_PREMATURE_CLOSE" (.-code error)))
                            (log/error :db-sync/node-response-stream-failed {:error error})))))
            (js/Promise.resolve nil))
          (p/let [buf (.arrayBuffer response)]
            (.end res (js/Buffer.from buf)))))
      (do
        (.end res)
        (js/Promise.resolve nil)))))
