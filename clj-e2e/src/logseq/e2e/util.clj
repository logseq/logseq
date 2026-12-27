(ns logseq.e2e.util
  (:refer-clojure :exclude [type])
  (:require [clojure.string :as string]
            [clojure.test :refer [is]]
            [jsonista.core :as json]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
            [logseq.e2e.playwright-page :as pw-page]
            [wally.main :as w]
            [wally.repl :as repl])
  (:import [com.microsoft.playwright
            Locator$PressSequentiallyOptions
            Locator$FilterOptions
            Locator$ClickOptions
            Locator$FocusOptions
            ConsoleMessage
            Page$GetByTextOptions
            Page$TextContentOptions
            Page$WaitForConditionOptions
            Playwright
            PlaywrightException
            TimeoutError]
           [com.microsoft.playwright.options
            MouseButton]
           [java.nio.charset StandardCharsets]
           [java.util Base64 Collections WeakHashMap]
           [java.util.function BooleanSupplier Consumer]
           [org.opentest4j AssertionFailedError]))

(def ui-settle-timeout-ms
  "Safety net for a wait on the app's own sign that an action took effect: a
  transaction rendered, a dialog closed, a graph became current. Such a wait
  returns as soon as the sign shows; this only bounds one that never does."
  30000)

(defn- elapsed-ms
  [start-ns]
  (quot (- (System/nanoTime) start-ns) 1000000))

(defn- print-wait-timeout!
  [what start-ns timeout-ms]
  (println (format "E2E-WAIT-TIMEOUT: %s, not seen after %d ms (bound %d ms)"
                   what (elapsed-ms start-ns) timeout-ms))
  (flush))

(def ^:private run-engine
  "Name of the selector engine `run-in-page` runs page functions with."
  "e2e-run")

(def ^:private run-engine-js
  "That selector engine. Its selector body is the base64 of the JSON of
  `{js, arg}` (UTF-8): it runs the page function `js` once for `arg` and
  returns a new element, outside the document, whose text is the JSON of
  `[value]`."
  "(() => {
     const run = (body) => {
       const bytes = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
       const { js, arg } = JSON.parse(new TextDecoder().decode(bytes));
       const value = (0, eval)('(' + js + ')')(arg);
       const out = document.createElement('e2e-run-value');
       out.textContent = JSON.stringify([value === undefined ? null : value]);
       return out;
     };
     return { query: (root, body) => run(body), queryAll: (root, body) => [run(body)] };
   })()")

(defonce ^:private playwrights-with-run-engine
  (Collections/synchronizedMap (WeakHashMap.)))

(defn install-run-engine!
  "Registers `run-in-page`'s selector engine with the Playwright instance
  wally made `page` with, once per instance. A document gets the engines
  registered when it loads, so this goes before the page, or a context made
  from its browser, loads the app."
  [page]
  (let [pw (get @@#'wally.main/page->playwright page)]
    (when-not pw
      (throw (ex-info "install-run-engine!: not a page wally made" {})))
    (when-not (.containsKey playwrights-with-run-engine pw)
      (.register (.selectors ^Playwright pw) run-engine run-engine-js)
      (.put playwrights-with-run-engine pw true))))

(defn- run-in-page
  "Runs the page function `js` once with `arg` (as JSON), for its value as
  JSON data: `[:ok value]`, or `[:timeout]` at `timeout-ms`. Should `js`
  throw, throws saying what it ran. Not an evaluate, which has no time
  limit, nor `waitForFunction`, which takes two calls to the page and, at
  its bound, cleans up by asking the page with no limit, so a renderer that
  freezes between those calls holds it. Instead it reads the text of the
  element that `install-run-engine!`'s selector engine makes by running
  `js`: one call to the page, which Playwright's driver gives up on at the
  bound, so a frozen renderer fails it at `timeout-ms`."
  [what js arg timeout-ms]
  (let [body (.encodeToString (Base64/getEncoder)
                              (.getBytes ^String (json/write-value-as-string {"js" js "arg" arg})
                                         StandardCharsets/UTF_8))]
    (try
      [:ok (first (json/read-value (.textContent (w/get-page) (str run-engine "=" body)
                                                 (doto (Page$TextContentOptions.)
                                                   (.setTimeout (double timeout-ms))))))]
      (catch TimeoutError _e
        [:timeout])
      (catch PlaywrightException e
        (throw (ex-info (format "E2E page function threw: %s (%s)"
                                what (first (string/split-lines (str (.getMessage e)))))
                        {:what what} e))))))

(def ^:private wait-report-prefix
  "Console prefix of the page side of `wait-for-page-fn`."
  "E2E-WAIT-REPORT ")

(defonce ^:private wait-count (atom 0))

(defn- start-wait-js
  "Page function, with `[token arg stopMs pollMs]`: checks the page function
  `js` for `arg`, and returns whether it holds. When it doesn't yet, checks
  it again every `pollMs`, for `stopMs` at most, and reports on the console,
  with the token, once it holds or should it throw."
  [js]
  (str "([token, arg, stopMs, pollMs]) => {
     const check = (" js ");
     if (check(arg)) return true;
     const report = (what) => console.debug('" wait-report-prefix "' + token + ' ' + what);
     const stop = performance.now() + stopMs;
     const tick = () => {
       let holds;
       try { holds = check(arg); } catch (e) { report('threw ' + e); return; }
       if (holds) report('ok');
       else if (performance.now() < stop) setTimeout(tick, pollMs);
     };
     setTimeout(tick, pollMs);
     return false;
   }"))

(defn wait-for-page-fn
  "Waits until the page function `js` returns truthy for `arg`, checked in
  the page every `poll-ms` (100), for at most `timeout-ms`
  (`ui-settle-timeout-ms`). Returns true once it does. At the bound, prints
  one greppable `E2E-WAIT-TIMEOUT` line saying what it waited for and how
  long, and returns false, so the caller's assertion fails on the state it
  finds. Should `js` itself throw, throws saying what it waited for.

  No part of the wait has its deadline in the page, so a frozen renderer
  fails it at the bound: one call (`run-in-page`, bounded by Playwright's
  driver) checks `js` and, when it doesn't hold yet, leaves the page
  checking it and reporting on the console once it does, and Playwright's
  `waitForCondition` waits here for that report, against a deadline in this
  process. Not `waitForFunction`: at its bound the driver cleans up by
  asking the page, with no limit, so a renderer that froze during the wait
  holds it. Should a new document load meanwhile, the checks start again
  there."
  [what js arg & {:keys [timeout-ms poll-ms] :or {timeout-ms ui-settle-timeout-ms poll-ms 100}}]
  (let [page (w/get-page)
        start (System/nanoTime)
        remaining #(max 1 (- timeout-ms (elapsed-ms start)))
        token (str (System/nanoTime) "-" (swap! wait-count inc))
        prefix (str wait-report-prefix token " ")
        *report (atom nil)
        *new-document (atom false)
        on-console (reify Consumer
                     (accept [_ msg]
                       (let [text (.text ^ConsoleMessage msg)]
                         (when (string/starts-with? text prefix)
                           (reset! *report (subs text (count prefix)))))))
        on-document (reify Consumer
                      (accept [_ _page] (reset! *new-document true)))
        timed-out! #(do (print-wait-timeout! what start timeout-ms) false)]
    (.onConsoleMessage page on-console)
    (.onDOMContentLoaded page on-document)
    (try
      (loop []
        (reset! *new-document false)
        ;; the page stops checking a little after this wait's bound
        (let [[status holds?] (run-in-page what (start-wait-js js)
                                           [token arg (int (+ (remaining) 5000)) (int poll-ms)]
                                           (remaining))]
          (cond
            (= :timeout status) (timed-out!)
            holds? true
            :else
            (let [seen? (try
                          (.waitForCondition page
                                             (reify BooleanSupplier
                                               (getAsBoolean [_] (or (some? @*report) @*new-document)))
                                             (doto (Page$WaitForConditionOptions.)
                                               (.setTimeout (double (remaining)))))
                          true
                          (catch TimeoutError _e
                            false))
                  report @*report]
              (cond
                (not seen?) (timed-out!)
                (= "ok" report) true
                (some? report) (throw (ex-info (format "E2E page function threw: %s (%s)" what report)
                                               {:what what}))
                :else (recur))))))
      (finally
        (.offConsoleMessage page on-console)
        (.offDOMContentLoaded page on-document)))))

(defn wait-for-page-fn!
  "As `wait-for-page-fn`, but throws at the bound, saying what it waited for
  and how long: for a wait the next steps can't go on without."
  [what js arg & {:keys [timeout-ms poll-ms] :or {timeout-ms ui-settle-timeout-ms poll-ms 100}}]
  (let [start (System/nanoTime)]
    (when-not (wait-for-page-fn what js arg :timeout-ms timeout-ms :poll-ms poll-ms)
      (throw (ex-info (format "E2E wait failed after %d ms (bound %d ms): %s"
                              (elapsed-ms start) timeout-ms what)
                      {:what what :bound-ms timeout-ms})))))

(defn page-value
  "The value of the page function `js` for `arg`, as JSON data (maps keyed by
  strings), for a read the page answers at once, or a step that changes it.
  Unlike `w/eval-js`, an evaluate with no time limit, this is bounded
  (`run-in-page`): a page that doesn't answer, as a frozen renderer, fails
  it at `timeout-ms` (`ui-settle-timeout-ms`), with the `E2E-WAIT-TIMEOUT`
  line, and it throws, saying what it read and how long it waited."
  [what js arg & {:keys [timeout-ms] :or {timeout-ms ui-settle-timeout-ms}}]
  (let [start (System/nanoTime)
        [status value] (run-in-page what js arg timeout-ms)]
    (when (= :timeout status)
      (print-wait-timeout! what start timeout-ms)
      (throw (ex-info (format "E2E page read failed after %d ms (bound %d ms): %s"
                              (elapsed-ms start) timeout-ms what)
                      {:what what :bound-ms timeout-ms})))
    value))

(def repeat-until-visible-deadline-ms
  "Bound on all of `repeat-until-visible`'s attempts together: no attempt
  starts after it. Each attempt keeps its own bounds (the visibility
  assertion's timeout, and those of the step it repeats)."
  60000)

(defn- not-visible-yet
  "Runs the visibility assertion on `q`: nil when `q` is visible, else the
  error that says it isn't there yet. That is the assertion's failure
  (`AssertionFailedError`) or a Playwright `TimeoutError`; any other error
  is a real failure, and it propagates."
  [q]
  (try
    (assert/assert-is-visible q)
    nil
    (catch AssertionFailedError e e)
    (catch TimeoutError e e)))

(defn print-retry!
  "Prints the greppable `E2E-RETRY` line for a failed attempt of a retrying
  helper: its name, attempt n/N, the query, `verdict` (retrying, or giving
  up), and the error's class and first message line."
  [helper attempt attempts q ^Throwable e verdict]
  (println (format "E2E-RETRY: %s attempt %d/%d failed, %s; query: %s; %s: %s"
                   helper attempt attempts verdict q (.getName (class e))
                   (-> (str (.getMessage e)) string/split-lines first str string/trim)))
  (flush))

(defn repeat-until-visible
  "Until `q` is visible, calls `repeat-fn` and then asserts `q` is visible:
  at most `n` + 1 attempts, and none starts after `deadline-ms`
  (`repeat-until-visible-deadline-ms`). An attempt that finds `q` not there
  yet prints an `E2E-RETRY` line. When none sees it, this throws the last
  attempt's error, as it is."
  [n q repeat-fn & {:keys [deadline-ms] :or {deadline-ms repeat-until-visible-deadline-ms}}]
  (when-not (w/visible? q)
    (let [start (System/nanoTime)
          attempts (inc n)]
      (loop [attempt 1]
        (repeat-fn)
        (when-let [e (not-visible-yet q)]
          (let [last? (= attempt attempts)
                past-deadline? (>= (elapsed-ms start) deadline-ms)]
            (print-retry! "repeat-until-visible" attempt attempts q e
                          (cond
                            last? "giving up"
                            past-deadline? (format "giving up at the %d ms deadline" deadline-ms)
                            :else "retrying"))
            (if (or last? past-deadline?)
              (throw e)
              (recur (inc attempt)))))))))

(defn wait-timeout
  [ms]
  (.waitForTimeout (w/get-page) ms))

(defn get-active-element
  []
  (w/-query "*:focus"))

(def editor-q ".editor-wrapper textarea")

(defn get-editor
  []
  (let [editor (w/-query editor-q)]
    (when (w/visible? editor-q)
      ;; ensure cursor exists
      ;; Sometimes when the editor exists, there isn't a blinking cursor,
      ;; causing subsequent operations (like pressing Enter) to fail.
      (.focus editor)
      editor)))

(defn get-edit-block-container
  []
  (assert/assert-have-count editor-q 1)
  (first (w/query ".ls-block" {:has (w/-query editor-q)})))

(defn input
  "Notice this will replace the existing input value with `text`"
  [text]
  (w/fill "*:focus" text))

(defn press-seq
  [text & {:keys [delay] :or {delay 0}}]
  (let [input-node (w/-query "*:focus")]
    (.pressSequentially input-node text
                        (.setDelay (Locator$PressSequentiallyOptions.) delay))))

(defn exit-edit
  "Esc out of the editor and wait until it's gone. An editor already on its
   way out (an Esc that closed a popup ends editing a moment later) can be
   detached while it's focused: then there's nothing to Esc, only to wait."
  []
  (when (w/visible? editor-q)
    (try
      (.focus (w/-query editor-q) (.setTimeout (Locator$FocusOptions.) 1000))
      (catch TimeoutError _e nil))
    (when (w/visible? editor-q)
      (k/esc)))
  (assert/assert-non-editor-mode))

(defn double-esc
  "Exits editing mode and ensure there's no action bar"
  []
  (when (w/visible? "div[data-radix-popper-content-wrapper]")
    (k/esc))
  (exit-edit)
  (when (w/visible? "div[data-radix-popper-content-wrapper]")
    (k/esc)))

(def ^:private keep-ctrl-k-js
  "Page function: keeps the next Ctrl+K (or Meta+K) keydown event that
  reaches the window in the bubble phase, where the app's shortcut handlers
  listen, so that once it has been dispatched `ctrl-k-taken-js` can tell
  whether the app took it. A key stopped on its way there, which the app's
  handlers never see, is not kept."
  "() => {
     if (window.__e2eCtrlKStop) window.__e2eCtrlKStop();
     const keep = (e) => {
       if ((e.ctrlKey || e.metaKey) && e.key && e.key.toLowerCase() === 'k') {
         window.__e2eCtrlK = e;
         window.removeEventListener('keydown', keep);
       }
     };
     window.__e2eCtrlK = null;
     window.__e2eCtrlKStop = () => window.removeEventListener('keydown', keep);
     window.addEventListener('keydown', keep);
   }")

(def ^:private ctrl-k-taken-js
  "Page function: whether the app took the Ctrl+K kept by `keep-ctrl-k-js`:
  its shortcut handler for Ctrl+K prevents the key's default."
  "() => {
     const e = window.__e2eCtrlK;
     if (window.__e2eCtrlKStop) window.__e2eCtrlKStop();
     window.__e2eCtrlK = null;
     return !!e && e.defaultPrevented;
   }")

(def ^:private cmdk-input-shown-js
  "Page function: whether a command palette input is shown, by the test
  Playwright's `isVisible` makes."
  "() => [...document.querySelectorAll('.cp__cmdk-search-input')].some((e) => {
     if (!e.checkVisibility() || getComputedStyle(e).visibility !== 'visible') return false;
     const r = e.getBoundingClientRect();
     return r.width > 0 && r.height > 0;
   })")

(def ^:private cmdk-dialog-js
  "Page function: whether a command palette dialog is in the page, such as
  one turned into the new-page or capture dialog. The app opens no palette
  on Ctrl+K while one exists, though those two keep its shortcuts on, so it
  takes the key."
  "() => !!document.querySelector('.ls-dialog-cmdk')")

(defn search
  "Types `text` into the command palette, opening it first. The app takes
  Ctrl+K at once but renders the palette later, later still under load (and
  128 ms later while a search mode is set). Looking for it right after the
  key and falling back to the search button let a palette that opened late
  cover the button, and the click failed after 10 s. So when the app took
  the key, with no palette dialog up to make it ignore the key, this waits
  for the palette. Otherwise, or when the palette never showed (after an
  `E2E-WAIT-TIMEOUT` line), it looks for the palette once, as before, and
  falls back to the button when it isn't there. Its checks up to the
  fallback are bounded page calls: the driver's `isVisible` has no time
  limit."
  [text]
  (if (page-value "search: whether the command palette is shown" cmdk-input-shown-js nil)
    (w/fill ".cp__cmdk-search-input" text)
    (let [dialog-up? (page-value "search: whether a command palette dialog is up" cmdk-dialog-js nil)]
      (page-value "search: keep the next Ctrl+K keydown" keep-ctrl-k-js nil)
      (k/press "ControlOrMeta+k")
      (when-not (or (and (page-value "search: whether the app took Ctrl+K" ctrl-k-taken-js nil)
                         (not dialog-up?)
                         (wait-for-page-fn "search: the command palette Ctrl+K opens" cmdk-input-shown-js nil))
                    (page-value "search: whether the command palette is shown" cmdk-input-shown-js nil))
        (double-esc)
        (assert/assert-in-normal-mode?)
        (w/click :#search-button))
      (w/wait-for ".cp__cmdk-search-input")
      (w/fill ".cp__cmdk-search-input" text))))

(defn search-and-click
  [search-text]
  (search search-text)
  (let [result (.first (w/get-by-test-id search-text))]
    (repeat-until-visible 5 result #(do
                                      (search search-text)
                                      (wait-timeout 300)))
    (w/click result)))

(defn wait-editor-gone
  ([]
   (wait-editor-gone ".editor-wrapper textarea"))
  ([editor]
   (w/wait-for-not-visible editor)))

(defn wait-editor-visible
  []
  (w/wait-for ".editor-wrapper textarea"))

(defn count-elements
  [q]
  (w/count* (w/-query q)))

(defn blocks-count
  "Blocks count including page title"
  []
  (count-elements ".ls-block:not(.block-add-button)"))

(defn page-blocks-count
  []
  (count-elements ".ls-page-blocks .page-blocks-inner .ls-block"))

(defn get-text
  [locator]
  (if (string? locator)
    (.textContent (w/-query locator))
    (.textContent locator)))

(defn get-edit-content
  []
  (when-let [editor (get-editor)]
    (get-text editor)))

(defn bounding-xy
  [locator]
  (let [box (.boundingBox locator)]
    [(.-x box) (.-y box)]))

(defn repeat-keyboard
  [n shortcut]
  (dotimes [_i n]
    (k/press shortcut {:delay 20})))

(defn get-page-blocks-contents
  []
  (w/all-text-contents ".ls-page-blocks .ls-block:not(.block-add-button) .block-title-wrap"))

(def mac? (= "Mac OS X" (System/getProperty "os.name")))

(defn login-test-account
  [& {:keys [username password]
      :or {username "e2etest"
           password "Logseq-e2e"}}]
  (w/eval-js "localStorage.setItem(\"login-enabled\",true);")
  (w/click ".toolbar-dots-btn")
  (w/click "div:text(\"Login\")")
  (input username)
  (k/tab)
  (input password)
  (w/click ".cp__user-login button[type=\"submit\"]")
  (w/wait-for-not-visible ".cp__user-login"))

(defn goto-journals
  []
  (search-and-click "Go to journals"))

(defn refresh-until-graph-loaded
  "Reload, waiting for the app's ready signal as the first load does, not a
  page title the old document can show too."
  []
  (pw-page/reload-and-wait-app-ready! "refresh-until-graph-loaded")
  (assert/assert-graph-loaded?))

(defn move-cursor-to-end
  []
  (k/press ["ControlOrMeta+a" "ArrowRight"]
           {:delay 20}))

(defn move-cursor-to-start
  []
  (k/press ["ControlOrMeta+a" "ArrowLeft"]
           {:delay 20}))

(defn input-command
  [command]
  (let [content (get-edit-content)]
    (when (and (not= (str (last content)) " ")
               (not= content ""))
      (press-seq " ")))
  (press-seq "/" {:delay 20})
  (w/wait-for ".ui__popover-content")
  (press-seq command {:delay 20})
  (w/click "a.menu-link.chosen"))

(defn set-tag
  "`hidden?`: some tags may be hidden from the UI, e.g. Page"
  [tag & {:keys [hidden?]
          :or {hidden? false}}]
  (press-seq " #" {:delay 20})
  (press-seq tag)
  (w/click (first (w/query (format "a.menu-link:has-text(\"%s\")" tag))))
  (when (and (not= (string/lower-case tag) "task") (not hidden?))
    ;; wait tag added on ui
    (assert/assert-is-visible
     (-> ".ls-block:not(.block-add-button)"
         (loc/filter :has ".editor-wrapper textarea")
         (loc/filter :has (format ".block-tag :text('%s')" tag))))))

(defn -query-last
  [q]
  (.last (w/-query q)))

(defn get-by-text
  [text exact?]
  (if exact?
    (.getByText (w/get-page) text (.setExact (Page$GetByTextOptions.) true))
    (.getByText (w/get-page) text)))

(defn right-click
  [q]
  (w/click q (-> (Locator$ClickOptions.) (.setButton MouseButton/RIGHT))))
