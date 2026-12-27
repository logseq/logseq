(ns frontend.common.thread-api-test
  "A thread-api call that fails, in any way, rejects the caller's promise,
  with an error that carries the thread-api's name, `:thread-api` in its
  ex-data: it's never left pending, nor thrown at the callee's transport. A
  call that succeeds resolves to its value, whatever it is, as before. Calls
  go as the app's do (see `frontend.test.thread-api-helper`).
  `remote-function` rejects for a throw; for a rejection it resolves to the
  error, as before (the node daemon answers that as the call's value), which
  the caller, reading it back, rejects with."
  (:require [cljs.test :refer [is]]
            [frontend.common.thread-api :as thread-api]
            [frontend.state :as state]
            [frontend.test.helper :include-macros true :refer [deftest-async]]
            [frontend.test.thread-api-helper :as th :refer [failing-apis rejected-with-name settled
                                                            with-comlink-worker with-thread-apis]]
            [frontend.worker.shared-service :as shared-service]
            [logseq.db :as ldb]
            [promesa.core :as p]))

(defn- invoke-outcome
  "How `state/<invoke-db-worker`'s call of :thread-api/test-call with `args`
  settles, the worker's :thread-api/test-call `api` (nil for none)."
  [api & args]
  (with-thread-apis {:thread-api/test-call api}
    #(with-comlink-worker
       (fn [] (settled (fn [] (apply state/<invoke-db-worker :thread-api/test-call args)))))))

(deftest-async invoke-db-worker-rejects-when-the-thread-api-throws-synchronously
  (p/let [ex-info-thrown (invoke-outcome (:sync-throw failing-apis) "arg")
          type-error-thrown (invoke-outcome (:sync-type-error failing-apis))]
    (rejected-with-name "an ex-info thrown" ex-info-thrown
                        :thread-api/test-call "the api threw" {:test/failure :sync-throw})
    (rejected-with-name "a TypeError thrown" type-error-thrown
                        :thread-api/test-call #"toUpperCase" {})))

(deftest-async invoke-db-worker-rejects-when-the-thread-api-rejects
  (p/let [ex-info-rejected (invoke-outcome (:async-reject failing-apis))
          type-error-rejected (invoke-outcome (:rejected-type-error failing-apis))]
    (rejected-with-name "an ex-info rejected" ex-info-rejected
                        :thread-api/test-call "the api rejected" {:test/failure :async-reject})
    (rejected-with-name "a TypeError rejected" type-error-rejected
                        :thread-api/test-call #"toUpperCase" {})))

(deftest-async invoke-db-worker-rejects-with-what-of-the-errors-data-writes
  ;; the rest of it as text: the error's message and its data that writes
  ;; still say what failed (the node daemon makes its response of them)
  (p/let [[_ e :as outcome] (invoke-outcome (:unwritable-data failing-apis))]
    (rejected-with-name "an ex-info whose data doesn't all write" outcome
                        :thread-api/test-call "the api threw" {:test/failure :unwritable-data})
    (is (string? (:test/fn (ex-data e))) "what doesn't write, as text")
    (is (= "kept" (get-in (ex-data e) [:test/nested :message]))
        "what writes, nested in what doesn't, as it is")
    (is (string? (get-in (ex-data e) [:test/nested :debug])) "what doesn't, nested, as text")))

(deftest-async invoke-db-worker-rejects-for-data-cyclic-or-too-deep-to-write
  ;; what of the error's data is cyclic, or deeper than the bound, as text,
  ;; cut short: the call still rejects, at once, with the rest
  (p/let [cyclic (invoke-outcome (:cyclic-data failing-apis))
          deep (invoke-outcome (:deep-data failing-apis))]
    (rejected-with-name "an ex-info with a cyclic JS object in its data" cyclic
                        :thread-api/test-call "the api threw" {:test/failure :cyclic-data})
    (is (string? (:test/obj (ex-data (second cyclic)))) "the cyclic object, as text")
    (rejected-with-name "an ex-info with data too deep" deep
                        :thread-api/test-call "the api threw" {:test/failure :deep-data})))

(deftest-async invoke-db-worker-rejects-for-an-unknown-thread-api
  (p/let [outcome (invoke-outcome nil)]
    (rejected-with-name "no such thread-api" outcome
                        :thread-api/test-call "not found thread-api: thread-api/test-call" {})))

(deftest-async invoke-db-worker-rejects-when-the-args-dont-write
  (p/let [called? (atom false)
          outcome (invoke-outcome (fn [& _] (reset! called? true) :called) {:f (fn [])})]
    (rejected-with-name "args with a fn" outcome :thread-api/test-call #"." {})
    (is (false? @called?) "the thread-api isn't called")))

(deftest-async invoke-db-worker-rejects-when-the-value-doesnt-write
  (p/let [outcome (invoke-outcome (:unwritable-result failing-apis))
          message-outcome (invoke-outcome (:unwritable-message failing-apis))]
    (rejected-with-name "a value with a fn" outcome :thread-api/test-call #"Cannot write" {})
    (rejected-with-name "a value with a fn as its :message" message-outcome
                        :thread-api/test-call #"Cannot write" {})))

(deftest-async invoke-db-worker-rejects-when-the-value-doesnt-read
  (p/let [outcome (with-comlink-worker
                    (fn [_method _args] (js/Promise.resolve "[\"^ \",\"~:broken"))
                    (fn [] (settled (fn [] (state/<invoke-db-worker :thread-api/test-call)))))]
    (rejected-with-name "a value that doesn't read" outcome :thread-api/test-call #"." {})))

(def ^:private values
  "Values a thread-api returns, some falsy, one like an error."
  [nil false 0 "" [] {} :ok
   {:ex-message "a map like an error" :ex-data {:a 1}}])

(deftest-async invoke-db-worker-resolves-to-any-value-as-before
  (p/let [outcomes (p/all
                    (for [[how api] [["returned" (fn [i] (nth values i))]
                                     ["resolved" (fn [i] (p/let [_ (p/delay 1)] (nth values i)))]]
                          i (range (count values))]
                      (p/let [outcome (invoke-outcome api i)]
                        [how (nth values i) outcome])))]
    (doseq [[how want outcome] outcomes]
      (is (= [:resolved want] outcome) (str "the call resolves to the value " how)))))

(deftest-async invoke-db-worker-rejects-for-an-error-returned-as-before
  ;; promesa makes a promise of an error a rejected one: an ex-info a
  ;; thread-api returns, rather than throws, rejects the call, as it did
  (p/let [outcome (invoke-outcome (fn [] (ex-info "an ex-info returned" {:returned true})))]
    (rejected-with-name "an ex-info returned" outcome
                        :thread-api/test-call "an ex-info returned" {:returned true})))

(defn- read-back
  "`outcome`, its error, when it's a rejection, read back as
  `state/<invoke-db-worker` reads `remote-function`'s."
  [[status e :as outcome]]
  (if (= :rejected status)
    [status (thread-api/remote-error :thread-api/test-call e)]
    outcome))

(defn- remote-function-outcome
  "How `remote-function`'s call of :thread-api/test-call with
  `args-transit-str` settles, the thread-api `api` (nil for none). No
  Comlink here to turn a throw into a rejection."
  [api args-transit-str]
  (with-thread-apis {:thread-api/test-call api}
    #(settled (fn [] (thread-api/remote-function "thread-api/test-call" args-transit-str)))))

(deftest-async remote-function-rejects-for-a-throw-and-never-throws
  (p/let [cases [["an ex-info thrown" (:sync-throw failing-apis) "[]"
                  "the api threw" {:test/failure :sync-throw}]
                 ["a TypeError thrown" (:sync-type-error failing-apis) "[]" #"toUpperCase" {}]
                 ["no such thread-api" nil "[]" "not found thread-api: thread-api/test-call" {}]
                 ["args that don't read" (fn [& _] :called) "[\"^ \",\"~:broken" #"." {}]
                 ["an ex-info whose data doesn't all write" (:unwritable-data failing-apis) "[]"
                  "the api threw" {:test/failure :unwritable-data}]]
          outcomes (p/all
                    (for [[what api args-transit-str message data] cases]
                      (p/let [outcome (remote-function-outcome api args-transit-str)]
                        [what outcome message data])))]
    (doseq [[what [status e :as outcome] message data] outcomes]
      (is (or (not= :rejected status) (string? e))
          (str what ": rejects with a transit-str, which any transport carries"))
      (rejected-with-name what (read-back outcome) :thread-api/test-call message data))))

(deftest-async remote-function-resolves-to-the-error-for-a-rejection-as-before
  ;; the error as transit; written after the write of a value that failed,
  ;; whose :message key it shares, too
  (p/let [cases [["an ex-info rejected" (:async-reject failing-apis)
                  "the api rejected" {:test/failure :async-reject}]
                 ["a TypeError rejected" (:rejected-type-error failing-apis) #"toUpperCase" {}]
                 ["a value that doesn't write" (:unwritable-result failing-apis) #"Cannot write" {}]
                 ["a value that doesn't write, a fn its :message" (:unwritable-message failing-apis)
                  #"Cannot write" {}]]
          outcomes (p/all
                    (for [[what api message data] cases]
                      (p/let [outcome (remote-function-outcome api "[]")]
                        [what outcome message data])))]
    (doseq [[what [status v] message data] outcomes]
      (is (= :resolved status) (str what ": resolves, as before"))
      (when (= :resolved status)
        (let [e (ldb/read-transit-str v)]
          (if (regexp? message)
            (is (re-find message (str (ex-message e))) (str what ": to the error, " (pr-str (ex-message e))))
            (is (= message (ex-message e)) (str what ": to the error")))
          (is (= data (select-keys (ex-data e) (keys data))) (str what ": its data")))))))

(deftest-async remote-function-resolves-to-the-value-as-transit
  (p/let [[status v] (remote-function-outcome (fn [x] {:echo x}) (ldb/write-transit-str [false]))]
    (is (= :resolved status))
    (is (= {:echo false} (ldb/read-transit-str v)))))

(defn- answer
  "A promise of the answer posted to `posted` (an atom of messages): its
  result, or its error as a rejection. Pending if none comes."
  [posted]
  (let [deadline (+ (js/Date.now) th/max-wait-ms)]
    (js/Promise.
     (fn [resolve reject]
       ((fn poll []
          (if-let [{:keys [result error]} (first @posted)]
            (if error (reject error) (resolve result))
            (when (< (js/Date.now) deadline)
              (js/setTimeout poll 5)))))))))

(deftest-async a-request-from-another-tab-is-answered-when-the-thread-api-throws
  ;; The tab holding the db (the master) runs another tab's request for it
  ;; and posts the answer back. A thread-api throwing synchronously there is
  ;; answered too, with the error: the request isn't left waiting.
  (p/let [posted (atom [])
          client-channel #js {:postMessage (fn [m] (swap! posted conj (js->clj m :keywordize-keys true)))}
          handler (#'shared-service/create-on-request-handler
                   client-channel
                   #js {"remoteInvoke" thread-api/remote-function})
          request #js {:data #js {:type "request"
                                  :method "remoteInvoke"
                                  :args #js ["thread-api/test-call" "[]"]
                                  :id 7}}
          outcome (with-thread-apis {:thread-api/test-call (:sync-throw failing-apis)}
                    (fn []
                      (try (handler request) (catch :default _ nil))
                      (settled #(answer posted))))]
    (is (= 7 (:id (first @posted))) "the request is answered")
    (rejected-with-name "the answer" (read-back outcome)
                        :thread-api/test-call "the api threw" {:test/failure :sync-throw})))
