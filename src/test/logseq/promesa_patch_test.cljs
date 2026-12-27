(ns logseq.promesa-patch-test
  "Regression tests for the local patch of promesa 11.0.678 in
  src/promesa-patch (REMOVE ON UPGRADE, together with the patch).

  In unpatched 11.0.678, once a callback throws while a promise drains its
  callback queue, every later callback of that drain is rejected with the
  first callback's error. `p/do!`, `p/let` and `(p/resolved nil)` start from
  one shared resolved-nil promise, so independent chains started in the same
  turn share a drain. Every `drain-` test below fails on unpatched 11.0.678;
  the `control-` tests pass with and without the patch.

  The harness never shares a promesa drain with the chains under test: each
  scenario starts its chains from a fresh macrotask and waits, with native
  timers and a native js/Promise, until every chain has settled."
  (:require [cljs.test :refer [is]]
            [frontend.test.helper :include-macros true :refer [deftest-async]]
            [promesa.core :as p]))

(defn- boom
  [tag]
  (throw (ex-info (str tag " threw") {:tag tag})))

(def ^:private max-wait-ms
  "How long a scenario may take to settle (generous, for loaded CI hosts)."
  3000)

(defn- run-chains
  "Calls `(start! watch)` from a fresh macrotask. `(watch label promise)`
  records how `promise` settles and returns it. Resolves, as a native
  js/Promise, to {label [:resolved value] or [:rejected message]} once every
  label in `labels` has settled, or after `max-wait-ms`."
  [labels start!]
  (js/Promise.
   (fn [resolve _]
     (js/setTimeout
      (fn []
        (let [settled (atom {})
              deadline (+ (js/Date.now) max-wait-ms)
              watch (fn [label promise]
                      (p/handle promise (fn [v e]
                                          (swap! settled assoc label
                                                 (if e [:rejected (ex-message e)] [:resolved v]))))
                      promise)
              poll (fn poll []
                     (if (or (every? #(contains? @settled %) labels)
                             (> (js/Date.now) deadline))
                       (resolve @settled)
                       (js/setTimeout poll 5)))]
          (start! watch)
          (js/setTimeout poll 5)))
      0))))

(defn- settles-as
  ([expected start!]
   (settles-as expected start! nil))
  ([expected start! message]
   (.then (run-chains (keys expected) start!)
          (fn [settled] (is (= expected settled) message)))))

(deftest-async drain-sync-throw-in-first-form-of-p-do!
  (settles-as {"A" [:rejected "A threw"] "B" [:resolved :b-done]}
              (fn [watch]
                (watch "A" (p/do! (boom "A") :a-done))
                (watch "B" (p/do! (identity nil) (p/delay 5) :b-done)))))

(deftest-async drain-sync-throw-in-first-binding-of-p-let
  (settles-as {"A" [:rejected "A threw"] "B" [:resolved :b-val]}
              (fn [watch]
                (watch "A" (p/let [x (boom "A")] x))
                (watch "B" (p/let [y (p/delay 1 :b-val)] y)))))

(deftest-async drain-throw-in-p-then-on-resolved-nil
  (settles-as {"A" [:rejected "A threw"] "B" [:resolved :b-val]}
              (fn [watch]
                (watch "A" (p/then (p/resolved nil) (fn [_] (boom "A"))))
                (watch "B" (p/then (p/resolved nil) (fn [_] :b-val))))))

(deftest-async drain-throw-in-second-form-after-a-nil-first-form
  (settles-as {"A" [:rejected "A threw"] "B" [:resolved :b-val]}
              (fn [watch]
                (watch "A" (p/do! (identity nil) (boom "A")))
                (watch "B" (p/do! (identity nil) :b-val)))))

(deftest-async drain-throwing-subscriber-of-a-pending-deferred
  (settles-as {"A" [:rejected "A threw"] "B" [:resolved [:b 1]]}
              (fn [watch]
                (let [d (p/deferred)]
                  (watch "A" (p/then d (fn [_] (boom "A"))))
                  (watch "B" (p/then d (fn [v] [:b v])))
                  (p/resolve! d 1)))))

(deftest-async drain-chains-started-before-and-after-the-thrower
  (settles-as {"before" [:resolved :before] "A" [:rejected "A threw"] "after" [:resolved :after]}
              (fn [watch]
                (watch "before" (p/do! :before))
                (watch "A" (p/do! (boom "A")))
                (watch "after" (p/do! :after)))))

(deftest-async drain-chain-started-in-an-earlier-microtask-of-the-same-turn
  (settles-as {"A" [:rejected "A threw"] "B" [:resolved :b-val]}
              (fn [watch]
                ;; this microtask is queued before A's drain runs
                (.then (js/Promise.resolve nil) (fn [_] (watch "B" (p/do! :b-val)) nil))
                (watch "A" (p/do! (boom "A"))))))

(deftest-async drain-catch-handler-returning-nil-inside-the-drain
  ;; The same drain-loop leak, not a p/catch change: the handler's nil
  ;; result becomes the shared resolved-nil promise, whose drain is still
  ;; running with the stale error, so 11.0.678 rejects the recovered chain.
  ;; p/catch itself is unchanged: see control-catch-returning-nil-on-a-rejected-promise.
  (settles-as {"A+catch" [:resolved nil] "A+catch+then" [:resolved :after-catch]}
              (fn [watch]
                (let [caught (watch "A+catch" (p/catch (p/do! (boom "A")) (fn [_] nil)))]
                  (watch "A+catch+then" (p/then caught (fn [_] :after-catch)))))))

(deftest-async control-semantics-unchanged-by-the-patch
  (-> (settles-as {"A" [:rejected "A threw"] "B" [:resolved :b-val]}
                  (fn [watch]
                    (watch "A" (p/do! :a1 (boom "A")))
                    (watch "B" (p/do! (identity nil) :b-val)))
                  "a non-nil first form: the second form's throw is in a drain of its own")
      (.then #(settles-as {"A+catch" [:resolved :recovered]}
                          (fn [watch]
                            (watch "A+catch" (p/catch (p/do! (boom "A")) (fn [_] :recovered))))
                          "a catch handler returning non-nil recovers"))
      (.then #(settles-as {"A" [:rejected "A threw"] "B" [:resolved :b-val]}
                          (fn [watch]
                            (watch "A" (p/do! (boom "A")))
                            (js/setTimeout (fn [] (watch "B" (p/do! :b-val))) 0))
                          "a chain started in the next macrotask"))
      (.then #(settles-as {"A" [:rejected "A threw"] "B" [:resolved :b-val]}
                          (fn [watch]
                            (watch "A" (p/do! (p/rejected (ex-info "A threw" {}))))
                            (watch "B" (p/do! :b-val)))
                          "returning (p/rejected e) instead of throwing"))
      (.then #(settles-as {"A+catch" [:resolved nil]}
                          (fn [watch]
                            (watch "A+catch" (p/catch (p/rejected (ex-info "A threw" {})) (fn [_] nil))))
                          "control-catch-returning-nil-on-a-rejected-promise: p/catch recovers with nil"))))
