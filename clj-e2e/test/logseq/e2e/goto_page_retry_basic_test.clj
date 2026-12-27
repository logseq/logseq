(ns logseq.e2e.goto-page-retry-basic-test
  "`page/goto-page`'s own retry, on a bare page (no app), with
  `util/search-and-click` stubbed: a first attempt that doesn't find the
  page's row yet, as the visibility assertion `search-and-click` gives up
  with or a Playwright timeout, is logged and tried once more after Esc;
  when the second fails too, its error propagates as it is; any other error
  propagates at once."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.page :as page]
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

(def ^:private count-escapes-js
  "Counts the Escape keydowns that reach the window."
  "() => { window.__e2eEscapes = 0;
           window.addEventListener('keydown', (e) => { if (e.key === 'Escape') window.__e2eEscapes++; }); }")

(defn- with-bare-page
  [f]
  (PlaywrightAssertions/setDefaultAssertionTimeout assertion-timeout-ms)
  (try
    (w/with-page-open
      (w/make-page {:headless true :persistent false :slow-mo 0})
      (.setContent (w/get-page) "<div id='app'></div>")
      (.evaluate (w/get-page) count-escapes-js)
      (f))
    (finally
      (PlaywrightAssertions/setDefaultAssertionTimeout playwright-assertion-timeout-ms))))

(use-fixtures :each with-bare-page)

(defn- escapes
  []
  (.evaluate (w/get-page) "() => window.__e2eEscapes"))

(defn- not-found!
  "What `search-and-click` throws when the page's row never shows: the
  visibility assertion's own error, from `repeat-until-visible` giving up."
  []
  (util/repeat-until-visible 0 "#target" (fn [])))

(defn- run-logged
  "Runs `f`, returning [its value or the error it threw, the E2E-RETRY lines
  it printed]. Prints its output too, so the lines show in the test log."
  [f]
  (let [*result (atom nil)
        out (with-out-str
              (reset! *result (try (f) (catch Throwable e e))))]
    (print out)
    (flush)
    [@*result (filterv #(string/starts-with? % "E2E-RETRY:") (string/split-lines out))]))

(defn- goto-page-lines
  [lines]
  (filterv #(string/includes? % "E2E-RETRY: goto-page ") lines))

(deftest retries-when-search-and-click-gives-up-not-visible
  (testing "the first search-and-click gives up with the visibility assertion's error; after Esc the second finds the page"
    (let [*calls (atom [])
          [result lines] (run-logged
                          #(with-redefs [util/search-and-click
                                         (fn [q]
                                           (swap! *calls conj q)
                                           (when (= 1 (count @*calls)) (not-found!)))]
                             (page/goto-page "Library")))
          lines (goto-page-lines lines)]
      (is (not (instance? Throwable result)) (str "threw: " result))
      (is (= ["Library" "Library"] @*calls))
      (is (= 1 (escapes)) "Esc before the second attempt")
      (is (= 1 (count lines)) (pr-str lines))
      (is (string/includes? (str (first lines)) "goto-page attempt 1/2 failed, retrying"))
      (is (string/includes? (str (first lines)) "query: Library"))
      (is (string/includes? (str (first lines)) "org.opentest4j.AssertionFailedError: Locator expected to be visible")))))

(deftest retries-a-timeout
  (testing "the first search-and-click times out; after Esc the second finds the page"
    (let [*calls (atom 0)
          [result lines] (run-logged
                          #(with-redefs [util/search-and-click
                                         (fn [_q]
                                           (when (= 1 (swap! *calls inc))
                                             (throw (TimeoutError. "Timeout 10000ms exceeded."))))]
                             (page/goto-page "Library")))
          lines (goto-page-lines lines)]
      (is (not (instance? Throwable result)) (str "threw: " result))
      (is (= 2 @*calls))
      (is (= 1 (escapes)))
      (is (= 1 (count lines)) (pr-str lines))
      (is (string/includes? (str (first lines))
                            "goto-page attempt 1/2 failed, retrying; query: Library; com.microsoft.playwright.TimeoutError: Timeout 10000ms exceeded.")))))

(deftest gives-up-after-the-second-attempt-with-its-error
  (testing "neither attempt finds the page: both logged, then the second attempt's own error"
    (let [*errors (atom [])
          [result lines] (run-logged
                          #(with-redefs [util/search-and-click
                                         (fn [_q]
                                           (try (not-found!)
                                                (catch AssertionFailedError e
                                                  (swap! *errors conj e)
                                                  (throw e))))]
                             (page/goto-page "Library")))
          lines (goto-page-lines lines)]
      (is (instance? AssertionFailedError result) (str "threw: " result))
      (is (= 2 (count @*errors)))
      (is (identical? (peek @*errors) result) "the last attempt's error, not a wrapper")
      (is (= 1 (escapes)) "Esc only between the attempts")
      (is (= ["goto-page attempt 1/2 failed, retrying"
              "goto-page attempt 2/2 failed, giving up"]
             (mapv #(re-find #"goto-page attempt \d+/\d+ failed, [a-z ]+" %) lines))))))

(deftest does-not-retry-other-errors
  (testing "an error that isn't 'not there yet' propagates from the first attempt, without Esc"
    (let [*calls (atom 0)
          error (PlaywrightException. "Target page, context or browser has been closed")
          [result lines] (run-logged
                          #(with-redefs [util/search-and-click
                                         (fn [_q] (swap! *calls inc) (throw error))]
                             (page/goto-page "Library")))]
      (is (identical? error result) (str "threw: " result))
      (is (= 1 @*calls))
      (is (zero? (escapes)))
      (is (empty? lines) lines))))
