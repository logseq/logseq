(ns logseq.db-sync.common
  (:require [cognitect.transit :as transit]
            [clojure.string :as string]
            [clojure.walk :as walk]
            [logseq.db-sync.platform.core :as platform]
            [logseq.db.sqlite.util :as sqlite-util]
            [promesa.core :as p]))

(defn cors-headers []
  #js {"Access-Control-Allow-Origin" "*"
       "Access-Control-Allow-Headers" "content-type,content-encoding,authorization,x-amz-meta-checksum,x-amz-meta-type"
       "Access-Control-Allow-Methods" "GET,POST,PUT,DELETE,OPTIONS,HEAD"
       "Access-Control-Expose-Headers" "content-type,content-encoding,content-length,cache-control,x-asset-type,x-asset-size,x-snapshot-row-count,x-snapshot-t,x-snapshot-checksum"})

(defn- stringify-uuid
  [value]
  (if (uuid? value)
    (str value)
    value))

(defn json-stringify
  "Serialize Clojure data as JSON, converting UUID instances to strings."
  [data]
  (js/JSON.stringify (clj->js (walk/postwalk stringify-uuid data))))

(defn json-response
  ([data] (json-response data 200))
  ([data status]
   (platform/response
    (json-stringify data)
    #js {:status status
         :headers (js/Object.assign
                   #js {"content-type" "application/json"}
                   (cors-headers))})))

(defn options-response []
  (platform/response nil #js {:status 204 :headers (cors-headers)}))

(defn get-sql-rows [^js result]
  (let [iter-fn (when result (aget result js/Symbol.iterator))]
    (cond
      (nil? result) []
      (fn? (.-toArray result)) (.toArray result)
      (fn? iter-fn) (vec (js/Array.from result))
      (array? (.-results result)) (.-results result)
      (array? (.-rows result)) (.-rows result)
      (array? result) (if (empty? result)
                        []
                        (let [first-row (first result)]
                          (cond
                            (array? (.-results first-row)) (.-results first-row)
                            (array? (.-rows first-row)) (.-rows first-row)
                            :else result)))
      :else [])))

(defn sql-exec
  [sql sql-str & args]
  (.apply (.-exec sql) sql (to-array (cons sql-str args))))

(defn <d1-run
  [^js db sql-str & args]
  (p/let [^js stmt (.prepare db sql-str)
          ^js stmt (if (seq args)
                     (.apply (.-bind stmt) stmt (to-array args))
                     stmt)]
    (.run stmt)))

(defn- with-session-db [^js db session-mode]
  (let [with-session (.-withSession db)]
    (if (fn? with-session)
      (if (some? session-mode)
        (.withSession db session-mode)
        (.withSession db))
      db)))

(defn <d1-all
  [^js db sql-or-opts & more]
  (let [[opts sql-str args] (if (map? sql-or-opts)
                              [sql-or-opts (first more) (rest more)]
                              [nil sql-or-opts more])
        session (with-session-db db (:session opts))]
    (p/let [^js stmt (.prepare session sql-str)
            ^js stmt (if (seq args)
                       (.apply (.-bind stmt) stmt (to-array args))
                       stmt)]
      (.all stmt))))

(defn read-json [request]
  (p/let [body (.text request)]
    (when (seq body)
      (js/JSON.parse body))))

(defn read-transit [value]
  (when (string? value)
    (sqlite-util/read-transit-str value)))

(defn write-transit [value]
  (sqlite-util/write-transit-str value))

(defn canonical-uuid
  "Return the transit canonical UUID value for any UUID/string spelling.

  transit-js accepts arbitrary strings in UUID positions and canonicalizes
  their bytes on decode. cljs.core/uuid preserves the original spelling, so
  server-constructed UUIDs must be canonicalized explicitly or a storage or
  wire round trip can observe a different identity."
  [value]
  (when (some? value)
    (transit/uuid (str value))))

(defn canonicalize-uuid-values
  "Canonicalize every transit UUID value nested in tx data."
  [value]
  (walk/postwalk
   (fn [x]
     (if (transit/uuid? x)
       (let [canonical (canonical-uuid x)]
         (if (= (str x) (str canonical)) x canonical))
       x))
   value))

(defn now-ms []
  (.now js/Date))

(defn upgrade-request? [request]
  (= "websocket"
     (string/lower-case (or (.get (.-headers request) "upgrade") ""))))
