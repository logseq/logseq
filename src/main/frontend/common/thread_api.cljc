(ns frontend.common.thread-api
  "Macro for defining thread apis, which is invokeable by other threads"
  #?(:cljs (:require-macros [frontend.common.thread-api]))
  #?(:cljs (:require [logseq.db :as ldb]
                     [promesa.core :as p]
                     [lambdaisland.glogi :as log])))

#?(:cljs
   (def *thread-apis (volatile! {})))

#_{:clojure-lsp/ignore [:clojure-lsp/unused-public-var]}
(defmacro defkeyword [& _args])

(defmacro def-thread-api
  "Define a api invokeable by other threads.
  e.g. (def-thread-api :thread-api/a-api [arg1 arg2] body)"
  [qualified-keyword-name params & body]
  (assert (= "thread-api" (namespace qualified-keyword-name)) qualified-keyword-name)
  (assert (vector? params) params)
  `(vswap! *thread-apis assoc
           ~qualified-keyword-name
           (fn ~(symbol (str "thread-api--" (name qualified-keyword-name))) ~params ~@body)))

#?(:cljs (def *profile (volatile! {})))

#?(:cljs
   (defn- write-transit-str-with-catch
     [v qualified-kw-str]
     (try
       (ldb/write-transit-str v)
       (catch :default e
         (log/error :thread-api-write-transit-failed qualified-kw-str)
         (throw e)))))

#?(:cljs
   (defn- writable-data
     "`data`, an error's, as transit writes it: each part of it that doesn't
     write (a fn, say) as its text, all else as it is (a record as a map).
     It walks into a collection only when the whole doesn't write, and only
     so far (16 levels, 256 items in one, 512 writes), what's beyond as its
     text, printed short: data cyclic (a JS object that holds itself) or deep
     can't keep it going. `data` itself, a map, stays one."
     [data]
     (let [writes (volatile! 0)
           as-text #(binding [*print-level* 4 *print-length* 16] (pr-str %))
           writes? (fn [x]
                     (vswap! writes inc)
                     (try (ldb/write-transit-str x) true (catch :default _ false)))
           walk (fn walk [x depth]
                  (let [walk' #(walk % (inc depth))]
                    (cond
                      (> @writes 512) (as-text x)
                      (writes? x) x
                      (or (not (coll? x)) (>= depth 16)
                          (and (pos? depth) (< 256 (bounded-count 257 x))))
                      (as-text x)
                      (map? x) (into {} (map (fn [[k v]] [(walk' k) (walk' v)])) x)
                      (vector? x) (mapv walk' x)
                      (set? x) (into #{} (map walk') x)
                      :else (apply list (map walk' x)))))]
       (walk data 0))))

#?(:cljs
   (defn- error->transit-str
     "What a call threw, `e`, as a transit-str, for the caller to read back
     (`remote-error`). Should it not write (a fn in an ex-info's data, say),
     as an ex-info with its message and its data, what of that doesn't write
     as text (`writable-data`). Only a throw comes here, after its write
     failed: a call that succeeds never does."
     [e qualified-kw-str]
     (try
       (write-transit-str-with-catch e qualified-kw-str)
       (catch :default _
         (ldb/write-transit-str
          (ex-info (or (ex-message e) (str e))
                   (writable-data (ex-data e))))))))

#?(:cljs
   (defn remote-function
     "Return a promise whose value is transit-str. A thread-api that rejects,
     or whose value doesn't write, resolves to the error, as before: the node
     daemon answers it as the call's value, and a caller reading it back
     rejects with it. A call that throws, before there's a promise (no such
     thread-api, args that don't read, the thread-api throwing), rejects,
     with what it threw as a transit-str: the caller reads it back with
     `remote-error`. It doesn't throw."
     [qualified-kw-str args-transit-str]
     (let [qkw (keyword qualified-kw-str)]
       (vswap! *profile update qkw inc)
       (try
         (if-let [f (@*thread-apis qkw)]
           (let [result (apply f (ldb/read-transit-str args-transit-str))
                 result-promise
                 (if (fn? result) ;; missionary task is a fn
                   (js/Promise. result)
                   result)]
             (->
              (p/let [result' result-promise]
                (write-transit-str-with-catch result' qualified-kw-str))
              (p/catch (fn [e] (write-transit-str-with-catch e qualified-kw-str)))))
           (throw (ex-info (str "not found thread-api: " qualified-kw-str) {})))
         (catch :default e
           (p/rejected (error->transit-str e qualified-kw-str)))))))

#?(:cljs
   (defn remote-error
     "The error a call to thread-api `qkw` on another thread rejects with,
     from `e`, what it failed with: a throw there, the transit-str
     `remote-function` rejected with, read back; or an error here, such as
     the error the call resolved to, read back, or the failure to send the
     call. An ex-info with the message and the data of what it failed with,
     and `qkw` in its data, as :thread-api."
     [qkw e]
     (let [cause (if (string? e)
                   (try (ldb/read-transit-str e) (catch :default _ e))
                   e)]
       (ex-info (or (ex-message cause) (str cause))
                (assoc (ex-data cause) :thread-api qkw)
                cause))))
