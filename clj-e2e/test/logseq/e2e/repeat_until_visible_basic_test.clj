(ns logseq.e2e.repeat-until-visible-basic-test
  "`util/repeat-until-visible`, the retry under `util/search-and-click`, on a
  bare page (no app): it retries when the element isn't there yet, it gives
  up with the original error, and it logs each retry. The test log shows
  these deliberate retries as `E2E-SELFTEST-RETRY` lines (`self-test-log`),
  not as the `E2E-RETRY` lines of real ones."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.self-test-log :as self-test-log]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import [com.microsoft.playwright PlaywrightException TimeoutError]
           [com.microsoft.playwright.assertions PlaywrightAssertions]
           [org.opentest4j AssertionFailedError]))

(def ^:private playwright-assertion-timeout-ms
  "Playwright's own default for an assertion."
  5000)

(def ^:private assertion-timeout-ms
  "Assertion timeout here, so an attempt that fails fails fast."
  300)

(defn- with-bare-page
  [f]
  (PlaywrightAssertions/setDefaultAssertionTimeout assertion-timeout-ms)
  (try
    (w/with-page-open
      (w/make-page {:headless true :persistent false :slow-mo 0})
      (.setContent (w/get-page) "<div id='app'></div>")
      (f))
    (finally
      (PlaywrightAssertions/setDefaultAssertionTimeout playwright-assertion-timeout-ms))))

(use-fixtures :each with-bare-page)

(defn- show-target!
  []
  (.evaluate (w/get-page)
             "document.getElementById('app').insertAdjacentHTML('beforeend', '<div id=\"target\" data-testid=\"Library\">Library</div>')"))

(deftest retries-when-the-first-attempt-is-not-visible
  (testing "the first attempt's visibility assertion fails; the second sees it"
    (let [*calls (atom 0)
          repeat-fn #(when (= 2 (swap! *calls inc)) (show-target!))
          [result lines] (self-test-log/run-logged #(util/repeat-until-visible 5 "#target" repeat-fn))]
      (is (not (instance? Throwable result)) (str "threw: " result))
      (is (= 2 @*calls))
      (is (= 1 (count lines)) lines)
      (is (string/includes? (str (first lines)) "repeat-until-visible attempt 1/6 failed, retrying"))
      (is (string/includes? (str (first lines)) "query: #target"))
      (is (string/includes? (str (first lines)) "org.opentest4j.AssertionFailedError: ")))))

(deftest retries-a-locator-as-search-and-click-passes-it
  (testing "a locator query, as `search-and-click`'s, shows in the log"
    (let [*calls (atom 0)
          q (.first (w/get-by-test-id "Library"))
          repeat-fn #(when (= 3 (swap! *calls inc)) (show-target!))
          [result lines] (self-test-log/run-logged #(util/repeat-until-visible 5 q repeat-fn))]
      (is (not (instance? Throwable result)) (str "threw: " result))
      (is (= 3 @*calls))
      (is (= ["attempt 1/6 failed, retrying" "attempt 2/6 failed, retrying"]
             (mapv #(re-find #"attempt \d+/\d+ failed, retrying" %) lines)))
      (is (every? #(string/includes? % "Library") lines) lines))))

(deftest gives-up-after-n-attempts-with-the-original-error
  (testing "no attempt sees it: n + 1 attempts, each logged, then the assertion's own error"
    (let [*calls (atom 0)
          repeat-fn #(swap! *calls inc)
          [result lines] (self-test-log/run-logged #(util/repeat-until-visible 3 "#target" repeat-fn))]
      (is (instance? AssertionFailedError result) (str "threw: " result))
      (is (= 4 @*calls))
      (is (= ["attempt 1/4 failed, retrying"
              "attempt 2/4 failed, retrying"
              "attempt 3/4 failed, retrying"
              "attempt 4/4 failed, giving up"]
             (mapv #(re-find #"attempt \d+/\d+ failed, [a-z ]+" %) lines)))
      (testing "the error is the assertion's, not a wrapper"
        (is (string/includes? (str (ex-message result)) "Locator expected to be visible"))
        (is (string/ends-with? (str (peek lines))
                               (str "org.opentest4j.AssertionFailedError: "
                                    (string/trim (first (string/split-lines (str (ex-message result)))))))
            (peek lines))))))

(deftest gives-up-at-the-deadline
  (testing "no attempt starts after the overall deadline"
    (let [*calls (atom 0)
          repeat-fn #(swap! *calls inc)
          [result lines] (self-test-log/run-logged
                          #(util/repeat-until-visible 5 "#target" repeat-fn :deadline-ms 1))]
      (is (instance? AssertionFailedError result) (str "threw: " result))
      (is (= 1 @*calls))
      (is (= 1 (count lines)) lines)
      (is (string/includes? (str (first lines)) "attempt 1/6 failed, giving up at the 1 ms deadline")))))

(deftest does-not-retry-other-errors
  (testing "an error that isn't 'not there yet' (the page closed) propagates from the first attempt"
    (let [*calls (atom 0)
          repeat-fn #(do (swap! *calls inc) (.close (w/get-page)))
          [result lines] (self-test-log/run-logged #(util/repeat-until-visible 5 "#target" repeat-fn))]
      (is (instance? PlaywrightException result) (str "threw: " result))
      (is (not (instance? TimeoutError result)) (str "threw: " result))
      (is (= 1 @*calls))
      (is (empty? lines) lines))))

(deftest replays-its-retry-lines-relabeled
  (testing "the test log gets the deliberate retries as E2E-SELFTEST-RETRY lines, with no E2E-RETRY in them; the assertions get them as printed"
    (let [*result (atom nil)
          replay (with-out-str
                   (reset! *result (self-test-log/run-logged #(util/repeat-until-visible 1 "#target" (fn [])))))
          [result lines] @*result
          replay-lines (string/split-lines replay)]
      (print replay)
      (flush)
      (is (instance? AssertionFailedError result) (str "threw: " result))
      (is (= ["E2E-RETRY: repeat-until-visible attempt 1/2 failed, retrying"
              "E2E-RETRY: repeat-until-visible attempt 2/2 failed, giving up"]
             (mapv #(re-find #"E2E-RETRY: repeat-until-visible attempt \d+/\d+ failed, [a-z ]+" %) lines)))
      (is (= (mapv #(string/replace-first % "E2E-RETRY:" "E2E-SELFTEST-RETRY:") lines)
             (filterv #(string/starts-with? % "E2E-SELFTEST-RETRY:") replay-lines)))
      (is (not-any? #(string/includes? % "E2E-RETRY") replay-lines) replay))))
