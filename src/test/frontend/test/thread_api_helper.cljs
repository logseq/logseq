(ns frontend.test.thread-api-helper
  "Helpers for tests of thread-api calls to the db worker, made as the app
  makes them: `state/<invoke-db-worker`, the db worker wrapped as
  `frontend.persist-db.browser` wraps it, through Comlink, over a
  MessageChannel, to `thread-api/remote-function` on the other side. Only
  the worker's thread-apis are the tests' own. Each call is waited on a
  bounded time (`max-wait-ms`): one still pending then counts as a hang."
  (:require ["comlink" :as Comlink]
            [cljs.test :refer [is]]
            [frontend.common.thread-api :as thread-api]
            [frontend.state :as state]
            [logseq.db :as ldb]
            [promesa.core :as p]))

(def max-wait-ms
  "How long a call may take to settle (generous, for loaded CI hosts)."
  2000)

(defn settled
  "A native promise of how `start!`'s call settles within `max-wait-ms`:
  [:resolved value], [:rejected error], [:threw error] when `start!` throws
  rather than return a promise, or [:pending] when it hasn't settled."
  [start!]
  (js/Promise.
   (fn [resolve _]
     (let [outcome (atom [:pending])
           deadline (+ (js/Date.now) max-wait-ms)]
       (try
         (.then (js/Promise.resolve (start!))
                #(reset! outcome [:resolved %])
                #(reset! outcome [:rejected %]))
         (catch :default e
           (reset! outcome [:threw e])))
       ((fn poll []
          (if (or (not= [:pending] @outcome) (> (js/Date.now) deadline))
            (resolve @outcome)
            (js/setTimeout poll 5))))))))

(defn with-thread-apis
  "Calls `f` (returning a promise) with `apis`, thread-api keyword to fn, or
  to nil for none, in `thread-api/*thread-apis`. Restores them once it has
  settled."
  [apis f]
  (let [prev @thread-api/*thread-apis]
    (vswap! thread-api/*thread-apis
            (fn [m] (reduce-kv (fn [m k v] (if v (assoc m k v) (dissoc m k))) m apis)))
    (.finally (js/Promise.resolve (f))
              #(vreset! thread-api/*thread-apis prev))))

(defn- wrapped-worker
  "The db worker as `frontend.persist-db.browser` wraps it: `proxy`, the
  worker's Comlink proxy, invoked with the thread-api's name and its args
  as transit, its value read back."
  [^js proxy]
  (fn [qkw & args]
    (p/let [result (.remoteInvoke proxy
                                  (str (namespace qkw) "/" (name qkw))
                                  (ldb/write-transit-str args))]
      (ldb/read-transit-str result))))

(defn with-comlink-worker
  "Calls `f` (returning a promise) with `state/*db-worker` the db worker as
  the app wraps it, over Comlink, `thread-api/remote-function` exposed on
  the other end of a MessageChannel; or, given `remote-invoke`, a fake of
  the worker's Comlink proxy's `remoteInvoke`. Restores the worker once it
  has settled."
  ([f] (with-comlink-worker nil f))
  ([remote-invoke f]
   (let [channel (js/MessageChannel.)
         port1 (.-port1 channel)
         port2 (.-port2 channel)
         prev @state/*db-worker
         proxy (if remote-invoke
                 #js {:remoteInvoke remote-invoke}
                 (do (Comlink/expose #js {"remoteInvoke" thread-api/remote-function} port2)
                     (Comlink/wrap port1)))]
     (.start port1)
     (reset! state/*db-worker (wrapped-worker proxy))
     (.finally (js/Promise.resolve (f))
               (fn []
                 (reset! state/*db-worker prev)
                 (.close port1)
                 (.close port2))))))

(defn- type-error
  "A nil bug: a TypeError, thrown synchronously."
  []
  (let [m {}]
    (.toUpperCase (:title m))))

(def failing-apis
  "Thread-apis failing each way a thread-api fails."
  {:sync-throw (fn [& _] (throw (ex-info "the api threw" {:test/failure :sync-throw})))
   :sync-type-error (fn [& _] (type-error))
   :async-reject (fn [& _]
                   (p/let [_ (p/delay 1)]
                     (throw (ex-info "the api rejected" {:test/failure :async-reject}))))
   :rejected-type-error (fn [& _] (p/let [_ (p/delay 1)] (type-error)))
   ;; an ex-info whose data doesn't all write: a fn in it
   :unwritable-data (fn [& _] (throw (ex-info "the api threw" {:test/failure :unwritable-data
                                                              :test/fn (fn [])
                                                              :test/nested {:message "kept"
                                                                            :debug (fn [])}})))
   ;; a JS object that holds itself: neither its write nor its print ends
   :cyclic-data (fn [& _] (let [o #js {:kept "yes"}]
                            (set! (.-self o) o)
                            (throw (ex-info "the api threw" {:test/failure :cyclic-data :test/obj o}))))
   ;; data deeper than any bound, a fn at its bottom
   :deep-data (fn [& _] (throw (ex-info "the api threw"
                                        {:test/failure :deep-data
                                         :test/deep (reduce (fn [m _] {:d m}) {:f (fn [])} (range 300))})))
   ;; a fn doesn't write to transit
   :unwritable-result (fn [& _] {:value (fn [])})
   ;; the same, its key the error's too: the error, written next, reads right
   :unwritable-message (fn [& _] {:message (fn [])})})

(defn rejected-with-name
  "Checks that `outcome` is a rejection with an ex-info carrying `qkw` as
  :thread-api, `message` (a string, or a regex) as its message, and `data`
  in its ex-data."
  [what outcome qkw message data]
  (let [[status e] outcome]
    (is (= :rejected status)
        (str what ": the call rejects (got " (pr-str status)
             (when (#{:resolved :threw} status) (str " " (pr-str e))) ")"))
    (when (= :rejected status)
      (is (= qkw (:thread-api (ex-data e))) (str what ": the error carries the thread-api's name"))
      (if (regexp? message)
        (is (re-find message (str (ex-message e))) (str what ": the error's message, " (pr-str (ex-message e))))
        (is (= message (ex-message e)) (str what ": the error's message")))
      (is (= data (select-keys (ex-data e) (keys data))) (str what ": the error's data")))))
