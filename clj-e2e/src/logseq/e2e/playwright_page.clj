(ns logseq.e2e.playwright-page
  "operations on playwright pages."
  (:require [clojure.string :as string]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.config :as config]
            [wally.main :as w])
  (:import [com.microsoft.playwright Page Page$NavigateOptions Page$ReloadOptions
            Page$WaitForFunctionOptions PlaywrightException TimeoutError]))

(defn get-test-url
  [port]
  (str "http://localhost:" (or port @config/*port) "?rtc-test=true"))

(def app-ready-signal
  "What `goto-and-wait-app-ready!` and `reload-and-wait-app-ready!` wait
   for, as printed in their log lines and failure messages."
  "app not restoring (logseq.api db/restoring? not true) + current graph + #search-button visible & enabled + page title visible")

(def ^:private app-ready-state-js
  "The app's own loaded state plus the UI the tests start from. The app sets
   `:db/restoring?` true at start and while a graph restores, and false once
   the graph is restored or created (`frontend.handler/start!` does it in the
   same `p/finally` that resolves `state/app-ready-promise`). The SDK getter
   returns null for false, so 'done' reads as not true; it can't be misread
   before start: nothing below renders until start has set it true. The
   header's #search-button renders once a graph is current, and the page
   title once the home page has content. Never throws, so it can be polled
   from the first byte of the page on."
  "() => {
     const s = {ready: false};
     try {
       const api = window.logseq && window.logseq.api;
       const get = api && api.get_state_from_store;
       s.apiLoaded = typeof get === 'function';
       if (s.apiLoaded) {
         s.dbRestoring = get('db/restoring?') === true;
         s.currentGraph = get('git/current-repo') || null;
       }
       const visible = (el) => {
         if (!el) return false;
         const r = el.getBoundingClientRect();
         return r.width > 0 && r.height > 0 && getComputedStyle(el).visibility !== 'hidden';
       };
       const btn = document.getElementById('search-button');
       s.searchButtonAttached = !!btn;
       s.searchButtonVisible = visible(btn);
       s.searchButtonEnabled = !!btn && !btn.disabled && btn.getAttribute('aria-disabled') !== 'true';
       s.pageTitleVisible = visible(document.querySelector('[data-testid=\"page title\"]'));
       s.ready = s.apiLoaded && !s.dbRestoring && !!s.currentGraph
         && s.searchButtonVisible && s.searchButtonEnabled && s.pageTitleVisible;
     } catch (e) {
       s.error = String(e);
     }
     return s;
   }")

(def ^:private app-ready-predicate-js
  (str "() => (" app-ready-state-js ")().ready"))

(defn- elapsed-ms
  [start-ns]
  (quot (- (System/nanoTime) start-ns) 1000000))

(defn- playwright-message
  "The one-line message of a Playwright error, without its stack."
  [^Throwable e]
  (let [m (str (.getMessage e))]
    (or (second (re-find #"message='([^\n]*)" m))
        (first (string/split-lines m)))))

(defn- app-ready-state
  "Last observed readiness, for the failure message. Best effort: the page
   may be unusable by then."
  [^Page page]
  (try
    (into (sorted-map) (.evaluate page app-ready-state-js))
    (catch Throwable e
      {:unavailable (playwright-message e)})))

(defn- fail-load!
  "Throws without chaining Playwright's error: the CLI prints the root
   cause's message, and this one says what was awaited and for how long."
  [^Page page {:keys [log-prefix load-name label]} start-ns ^Throwable cause what]
  (let [ms (elapsed-ms start-ns)
        bound @config/*app-ready-timeout-ms
        msg (format "E2E %s (%s) failed after %d ms (bound %d ms): %s. Waited for: %s. Last state: %s. URL: %s"
                    load-name label ms bound what app-ready-signal
                    (pr-str (app-ready-state page))
                    (try (.url page) (catch Throwable _ "?")))]
    (println (format "%s: FAILED after %d ms (%s; signal: %s)" log-prefix ms label app-ready-signal))
    (flush)
    (throw (ex-info msg {:label label :elapsed-ms ms :bound-ms bound
                         :playwright-error (playwright-message cause)}))))

(defn- load-and-wait-app-ready!
  "Runs `load!` (given the page and a timeout in ms), then blocks until the
   app reports itself ready (see `app-ready-signal`), all within
   `config/*app-ready-timeout-ms` from the start of the load. Prints one
   `<log-prefix>: <n> ms` line, or throws saying what it waited for and for
   how long. Returns the time taken in ms."
  [{:keys [log-prefix label] :as opts} load!]
  (let [page (w/get-page)
        bound @config/*app-ready-timeout-ms
        start (System/nanoTime)
        remaining #(double (max 1 (- bound (elapsed-ms start))))]
    (try
      (load! page (remaining))
      (catch TimeoutError e
        (fail-load! page opts start e "the page did not reach the load event"))
      (catch PlaywrightException e
        (fail-load! page opts start e (str "loading the page failed: " (playwright-message e)))))
    (try
      (.waitForFunction page app-ready-predicate-js nil
                        (-> (Page$WaitForFunctionOptions.)
                            (.setTimeout (remaining))
                            (.setPollingInterval 100.0)))
      (catch TimeoutError e
        (fail-load! page opts start e "the app never reported ready"))
      (catch PlaywrightException e
        (fail-load! page opts start e (str "waiting for the app failed: " (playwright-message e)))))
    (let [ms (elapsed-ms start)]
      (println (format "%s: %d ms (%s; signal: %s)" log-prefix ms label app-ready-signal))
      (flush)
      ms)))

(defn goto-and-wait-app-ready!
  "First load of the app in the current page: navigate to `url` and wait
   for the app's ready signal instead of a fixed timeout. Logs
   `E2E-FIRST-LOAD: <n> ms (<label>; ...)`."
  [url label]
  (load-and-wait-app-ready!
   {:log-prefix "E2E-FIRST-LOAD" :load-name "first load" :label label}
   (fn [^Page page timeout]
     (.navigate page url (-> (Page$NavigateOptions.) (.setTimeout timeout))))))

(defn reload-and-wait-app-ready!
  "Reload the current page and wait for the app's ready signal instead of a
   fixed timeout. Logs `E2E-RELOAD: <n> ms (<label>; ...)`."
  [label]
  (load-and-wait-app-ready!
   {:log-prefix "E2E-RELOAD" :load-name "reload" :label label}
   (fn [^Page page timeout]
     (.reload page (-> (Page$ReloadOptions.) (.setTimeout timeout))))))

(defn get-pages
  [pw-ctx]
  (.pages pw-ctx))

(defn open-pages
  "Pages in same pw-ctx share cookies and storages"
  [pw-ctx n]
  (let [url (get-test-url nil)]
    (dotimes [i n]
      (let [page (.newPage pw-ctx)]
        ;; wait the demo graph loaded
        (w/with-page page
          (goto-and-wait-app-ready! url (format "open-pages tab %d/%d" (inc i) n))
          (assert/assert-graph-loaded?))))))

(defn close-pages
  [pages]
  (doseq [p pages]
    (.close p)))
