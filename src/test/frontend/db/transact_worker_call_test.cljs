(ns frontend.db.transact-worker-call-test
  "A write to the db worker (`frontend.db.transact/apply-outliner-ops`, which
  the editor's save goes through, and `transact`, both through `worker-call`)
  whose call fails, in any way, rejects, with an error that carries the
  thread-api's name, as when the worker answers a save as failed: the save
  is never left pending, and nothing is thrown out of `worker-call`'s go
  block. A write that succeeds resolves to the worker's value, as before.

  Calls go as the app's do (see `frontend.test.thread-api-helper`): only the
  worker's thread-apis are the tests' own."
  (:require [cljs.test :refer [is]]
            [frontend.db.transact :as db-transact]
            [frontend.state :as state]
            [frontend.test.helper :include-macros true :refer [deftest-async]]
            [frontend.test.thread-api-helper :refer [failing-apis rejected-with-name settled
                                                     with-comlink-worker with-thread-apis]]
            [frontend.util :as util]
            [logseq.db :as ldb]))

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

(defn- save-block!
  "The editor's save of a block's text, as `ui-outliner-tx/transact!` sends
  it: `ops`, by default a :save-block."
  ([] (save-block! [[:save-block [{:block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                                   :block/title "the user's edit"} {}]]]))
  ([ops]
   (let [prev util/node-test?]
     ;; take the app's path: in node tests it calls the outliner directly
     (set! util/node-test? false)
     (try
       (db-transact/apply-outliner-ops nil ops {})
       (finally (set! util/node-test? prev))))))

(defn- transact!
  []
  (db-transact/transact (fn [repo tx-data tx-meta]
                          (state/<invoke-db-worker :thread-api/transact repo tx-data tx-meta {}))
                        "test-repo"
                        [{:block/uuid #uuid "11111111-1111-1111-1111-111111111111"
                          :block/title "the user's edit"}]
                        {:outliner-op :save-block}))

(defn- write-outcome
  "How the write `start!` settles, the worker's thread-apis `apis` (and its
  Comlink proxy's `remoteInvoke` faked with `remote-invoke`, if given):
  {:write outcome :uncaught [...]}, the errors left uncaught meanwhile."
  ([apis start!] (write-outcome apis nil start!))
  ([apis remote-invoke start!]
   (let [uncaught (atom [])
         restore-listeners (capture-uncaught! uncaught)]
     (-> (with-thread-apis (merge {:thread-api/undo-redo-set-pending-editor-info (fn [& _] nil)} apis)
           #(with-comlink-worker remote-invoke (fn [] (settled start!))))
         (.then (fn [outcome]
                  ;; lets errors thrown right after the write settles surface
                  (js/Promise. (fn [resolve _]
                                 (js/setTimeout (fn []
                                                  (restore-listeners)
                                                  (resolve {:write outcome :uncaught @uncaught}))
                                                50)))))))))

(defn- rejected
  [what {:keys [write uncaught]} qkw message data]
  (rejected-with-name what write qkw message data)
  (is (empty? uncaught) (str what ": nothing thrown uncaught, got " (pr-str uncaught))))

(deftest-async a-save-rejects-when-the-thread-api-throws
  (.then (write-outcome {:thread-api/apply-outliner-ops (:sync-throw failing-apis)} save-block!)
         #(rejected "a save, its thread-api throwing" % :thread-api/apply-outliner-ops
                    "the api threw" {:test/failure :sync-throw})))

(deftest-async a-save-rejects-when-the-thread-api-hits-a-type-error
  (.then (write-outcome {:thread-api/apply-outliner-ops (:sync-type-error failing-apis)} save-block!)
         #(rejected "a save, its thread-api hitting a TypeError" % :thread-api/apply-outliner-ops
                    #"toUpperCase" {})))

(deftest-async a-save-rejects-when-the-thread-api-rejects
  (.then (write-outcome {:thread-api/apply-outliner-ops (:async-reject failing-apis)} save-block!)
         #(rejected "a save, its thread-api rejecting" % :thread-api/apply-outliner-ops
                    "the api rejected" {:test/failure :async-reject})))

(deftest-async a-save-rejects-for-an-unknown-thread-api
  (.then (write-outcome {:thread-api/apply-outliner-ops nil} save-block!)
         #(rejected "a save, no such thread-api" % :thread-api/apply-outliner-ops
                    "not found thread-api: thread-api/apply-outliner-ops" {})))

(deftest-async a-save-rejects-when-its-ops-dont-write
  (.then (write-outcome {:thread-api/apply-outliner-ops (fn [& _] nil)}
                        #(save-block! [[:save-block [{:block/uuid #uuid "22222222-2222-2222-2222-222222222222"
                                                      :block/title (fn [])} {}]]]))
         #(rejected "a save, its ops a fn" % :thread-api/apply-outliner-ops #"." {})))

(deftest-async a-save-rejects-when-its-value-doesnt-write
  (.then (write-outcome {:thread-api/apply-outliner-ops (:unwritable-result failing-apis)} save-block!)
         #(rejected "a save, its value a fn" % :thread-api/apply-outliner-ops #"." {})))

(deftest-async a-save-rejects-when-its-value-doesnt-read
  (.then (write-outcome {}
                        (fn [method _args]
                          (js/Promise.resolve (if (= "thread-api/apply-outliner-ops" method)
                                                "[\"^ \",\"~:broken"
                                                (ldb/write-transit-str nil))))
                        save-block!)
         #(rejected "a save, its value not transit" % :thread-api/apply-outliner-ops #"." {})))

(deftest-async a-transact-rejects-when-the-thread-api-throws
  (.then (write-outcome {:thread-api/transact (:sync-throw failing-apis)} transact!)
         #(rejected "a transact, its thread-api throwing" % :thread-api/transact
                    "the api threw" {:test/failure :sync-throw})))

(deftest-async a-save-resolves-to-the-worker-value-as-before
  (-> (write-outcome {:thread-api/apply-outliner-ops (fn [& _] {:tx-id 1})} save-block!)
      (.then (fn [{:keys [write uncaught]}]
               (is (= [:resolved {:tx-id 1}] write))
               (is (empty? uncaught))))
      (.then #(write-outcome {:thread-api/apply-outliner-ops (fn [& _] nil)} save-block!))
      (.then (fn [{:keys [write uncaught]}]
               (is (= [:resolved nil] write))
               (is (empty? uncaught))))
      (.then #(write-outcome {:thread-api/apply-outliner-ops (fn [& _] false)} save-block!))
      (.then (fn [{:keys [write uncaught]}]
               (is (= [:resolved false] write))
               (is (empty? uncaught))))))

(deftest-async a-save-the-worker-answers-as-failed-rejects-as-before
  ;; the reply `select-block-save-reply-basic-test` fails a save with
  (.then (write-outcome {}
                        (fn [method _args]
                          (js/Promise.resolve
                           (ldb/write-transit-str (when (= "thread-api/apply-outliner-ops" method)
                                                    {:ex-message "e2e: the save failed" :ex-data {:e2e true}}))))
                        save-block!)
         (fn [{:keys [write uncaught]}]
           (is (= [:rejected {:ex-message "e2e: the save failed" :ex-data {:e2e true}}] write))
           (is (empty? uncaught)))))
