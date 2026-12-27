(ns frontend.db.transact-promesa-drain-test
  "Regression tests for the local patch of promesa 11.0.678 in
  src/promesa-patch (REMOVE ON UPGRADE, together with the patch), on the
  real write path: frontend.db.transact/transact and apply-outliner-ops.

  On unpatched 11.0.678, an unrelated chain whose first step throws, started
  from a core.async go block in the same dispatch batch as the write (as the
  events bus and worker-call do), shares a promesa drain with the write's
  first step. The write is then never sent to the db worker and its promise
  never settles. Every `write-` test below fails on unpatched 11.0.678.

  Only the db worker is faked, with the same shape as the wrapped worker in
  frontend.persist-db.browser. Each scenario starts from a fresh macrotask
  and waits with native timers until the write settles, so the harness never
  shares a promesa drain with the chains under test."
  (:require [cljs.core.async :as async]
            [cljs.test :refer [is]]
            [frontend.db.transact :as db-transact]
            [frontend.state :as state]
            [frontend.test.helper :include-macros true :refer [deftest-async]]
            [frontend.util :as util]
            [logseq.db :as ldb]
            [promesa.core :as p]))

(defn- fake-wrapped-worker
  "Records the method of each call that reaches the worker."
  [calls]
  (let [remote-invoke (fn [method args-str]
                        (swap! calls conj [method (ldb/read-transit-str args-str)])
                        (js/Promise.resolve (ldb/write-transit-str {:ok method})))]
    (fn [qkw & args]
      (p/let [result (remote-invoke (str (namespace qkw) "/" (name qkw))
                                    (ldb/write-transit-str args))]
        (ldb/read-transit-str result)))))

(defn- worker-transact
  [repo tx-data tx-meta]
  (state/<invoke-db-worker :thread-api/transact repo tx-data tx-meta {}))

(defn- outcome
  [promise]
  (cond (p/pending? promise) :pending
        (p/rejected? promise) [:rejected (ex-message (unchecked-get promise "value"))]
        :else [:resolved @promise]))

(defn- capture-uncaught!
  "Records uncaught exceptions (a core.async go block rethrows there) instead
  of passing them to the existing listeners, which would end the test run.
  Returns a fn that restores the listeners."
  [errors]
  (let [prev (vec (.listeners js/process "uncaughtException"))
        handler (fn [e] (swap! errors conj (ex-message e)))]
    (.removeAllListeners js/process "uncaughtException")
    (.on js/process "uncaughtException" handler)
    (fn []
      (.off js/process "uncaughtException" handler)
      (doseq [l prev] (.on js/process "uncaughtException" l)))))

(def ^:private max-wait-ms
  "How long a write may take to settle (generous, for loaded CI hosts)."
  3000)

(defn- run-scenario
  "Calls `start!` (which returns the write's promise) from a fresh macrotask
  with the fake worker installed. Once the write has settled (or after
  `max-wait-ms`, when it hasn't), resolves as a native js/Promise to
  {:methods [...] :write outcome :uncaught [...]}."
  [start!]
  (js/Promise.
   (fn [resolve _]
     (js/setTimeout
      (fn []
        (let [calls (atom [])
              uncaught (atom [])
              restore-listeners (capture-uncaught! uncaught)
              prev-worker @state/*db-worker
              _ (reset! state/*db-worker (fake-wrapped-worker calls))
              write (start!)
              deadline (+ (js/Date.now) max-wait-ms)
              finish (fn []
                       (restore-listeners)
                       (reset! state/*db-worker prev-worker)
                       (resolve {:methods (mapv first @calls)
                                 :write (outcome write)
                                 :uncaught @uncaught}))
              poll (fn poll []
                     (if (or (not (p/pending? write)) (> (js/Date.now) deadline))
                       ;; let errors thrown right after the write settles surface
                       (js/setTimeout finish 50)
                       (js/setTimeout poll 5)))]
          (js/setTimeout poll 5)))
      0))))

(defn- transact!
  []
  (db-transact/transact worker-transact "test-repo"
                        [{:block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                          :block/title "the user's edit"}]
                        {:outliner-op :save-block}))

(defn- apply-outliner-ops!
  []
  (let [prev util/node-test?]
    ;; take the app's path: in node tests it calls the outliner directly
    (set! util/node-test? false)
    (try
      (db-transact/apply-outliner-ops nil [[:save-block [{:block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                                                          :block/title "the user's edit"} {}]]] {})
      (finally (set! util/node-test? prev)))))

(defn- handled
  "Keeps a chain's own rejection from being unhandled."
  [promise]
  (p/catch promise (fn [_] :handled))
  nil)

(defn- throwing-chain
  "An unrelated chain whose first step throws synchronously, e.g. a guard."
  []
  (p/do! (throw (ex-info "unrelated chain failed" {}))))

(defn- type-error-chain
  "An unrelated chain whose first binding hits a nil bug."
  []
  (let [m {}]
    (p/let [title (.toUpperCase (:title m))]
      title)))

(defn- in-go
  "Starts `chain-f` from a core.async go block, as the events bus and
  worker-call do, i.e. in the same core.async dispatch batch as the write's
  own go block."
  [chain-f]
  (let [out (p/deferred)]
    (async/go (p/handle (chain-f) (fn [v e] (if e (p/reject! out e) (p/resolve! out v)))))
    out))

(defn- sent-and-resolved
  [method {sent :methods :keys [write uncaught]}]
  (is (some #{method} sent) (str method " reaches the worker"))
  (is (= [:resolved {:ok method}] write) "the write's promise resolves with the worker's result")
  (is (empty? uncaught) "no uncaught error"))

(deftest-async control-write-without-a-throwing-chain
  (.then (run-scenario transact!)
         #(sent-and-resolved "thread-api/transact" %)))

(deftest-async write-transact-when-a-go-dispatched-chain-throws-before-it
  (.then (run-scenario #(do (handled (in-go throwing-chain)) (transact!)))
         #(sent-and-resolved "thread-api/transact" %)))

(deftest-async write-transact-when-a-go-dispatched-chain-throws-after-it
  (.then (run-scenario #(let [write (transact!)] (handled (in-go throwing-chain)) write))
         #(sent-and-resolved "thread-api/transact" %)))

(deftest-async write-transact-when-a-go-dispatched-chain-hits-a-type-error
  (.then (run-scenario #(do (handled (in-go type-error-chain)) (transact!)))
         #(sent-and-resolved "thread-api/transact" %)))

(deftest-async write-apply-outliner-ops-when-a-go-dispatched-chain-throws
  (.then (run-scenario #(do (handled (in-go throwing-chain)) (apply-outliner-ops!)))
         #(sent-and-resolved "thread-api/apply-outliner-ops" %)))
