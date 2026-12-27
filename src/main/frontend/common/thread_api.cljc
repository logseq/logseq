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
   (defn- write-transit-str*
     "`v` as a transit-str. The transit writer clears its cache once a write
     is done; a write that fails leaves it, and the next write would write
     what it cached as codes its reader can't read: a write of nil clears it."
     [v]
     (try
       (ldb/write-transit-str v)
       (catch :default e
         (ldb/write-transit-str nil)
         (throw e)))))

#?(:cljs
   (defn- write-transit-str-with-catch
     [v qualified-kw-str]
     (try
       (write-transit-str* v)
       (catch :default e
         (log/error :thread-api-write-transit-failed qualified-kw-str)
         (throw e)))))

#?(:cljs
   (defn- error->transit-str
     "What a call failed with, `e`, as a transit-str, for the caller to read
     back (`remote-error`). An ex-info or a js/Error as itself. Another error
     (a TypeError, say), which transit doesn't write, as a js/Error with its
     text. Should it not write (a fn in an ex-info's data, say), as an
     ex-info with its message and its data, what of that doesn't write as
     text."
     [e qualified-kw-str]
     (let [e' (if (and (instance? js/Error e)
                       (not (instance? ExceptionInfo e))
                       (not (identical? js/Error (type e))))
                (js/Error. (str e))
                e)]
       (try
         (write-transit-str-with-catch e' qualified-kw-str)
         (catch :default _
           (let [writable #(try (write-transit-str* %) % (catch :default _ (pr-str %)))]
             (write-transit-str*
              (ex-info (or (ex-message e') (str e'))
                       (-> (ex-data e') (update-keys writable) (update-vals writable))))))))))

#?(:cljs
   (defn remote-function
     "Return a promise whose value is transit-str. Should the call fail in any
     way (no such thread-api, args that don't read, the thread-api throwing or
     rejecting, a value that doesn't write), the promise rejects, with what it
     failed with as a transit-str: the caller reads it back with
     `remote-error`. It neither throws nor resolves to the error."
     [qualified-kw-str args-transit-str]
     (let [qkw (keyword qualified-kw-str)]
       (vswap! *profile update qkw inc)
       (->
        (try
          (if-let [f (@*thread-apis qkw)]
            (let [result (apply f (ldb/read-transit-str args-transit-str))
                  result-promise
                  (if (fn? result) ;; missionary task is a fn
                    (js/Promise. result)
                    result)]
              (p/let [result' result-promise]
                (write-transit-str-with-catch result' qualified-kw-str)))
            (throw (ex-info (str "not found thread-api: " qualified-kw-str) {})))
          ;; thrown before there's a promise to reject
          (catch :default e
            (p/rejected e)))
        (p/catch (fn [e] (p/rejected (error->transit-str e qualified-kw-str))))))))

#?(:cljs
   (defn remote-error
     "The error a call to thread-api `qkw` on another thread rejects with,
     from `e`, what it failed with: there, what `remote-function` rejected
     with, a transit-str, read back; here, the failure to send the call or
     to read its value. An ex-info with the message and the data of what it
     failed with, and `qkw` in its data, as :thread-api."
     [qkw e]
     (let [cause (if (string? e)
                   (try (ldb/read-transit-str e) (catch :default _ e))
                   e)]
       (ex-info (or (ex-message cause) (str cause))
                (assoc (ex-data cause) :thread-api qkw)
                cause))))
