(ns logseq.e2e.worker-call-reject-basic-test
  "A save the db worker fails, the thread-api throwing there, fails as a save
  the worker answers as failed does: the editor stays open on the block, its
  text as typed, and responsive; the app logs `:worker-request-failed`; and
  once the worker saves again, leaving the editor saves that same text.
  Nothing waits forever on the failed save, nor is thrown uncaught. So too
  in a second tab, whose db worker has the tab that holds the db run its
  requests.
  The test makes the worker throw: an init script rewrites the app's
  requests to apply outliner ops, while `window.__e2eFault.on` is true,
  their opts not a map, which `thread-api/apply-outliner-ops` throws on.
  Nothing in the app is changed for the test."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.page :as page]
            [logseq.e2e.playwright-page :as pw-page]
            [logseq.e2e.settings :as settings]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import (com.microsoft.playwright ConsoleMessage)
           (java.util.function Consumer)))

(def ^:private fault-js
  "Init script: counts the app's requests to the db worker to apply outliner
  ops (`sent`) and the worker's replies to them (`answered`). While
  `window.__e2eFault.on` is true, it rewrites each such request's args (a
  transit list: repo, ops, opts) with opts 1, not a map: the thread-api
  throws on them, in the worker (`faulted`), and the worker's reply is that
  throw (`thrown`). It also notes every message to and from a worker by
  animation frame (`frame`, `busy`), and every request still waiting for
  its reply (`pending`, numbered), for `wait-for-quiet!`. (As in
  `leave-edit-save-reply-basic-test`.)"
  "(() => {
     const s = window.__e2eFault = { on: false, sent: 0, answered: 0, faulted: 0, thrown: 0,
                                     frame: 0, busy: 0, seq: 0, mark: 0, pending: new Map(), error: null };
     const tick = () => {
       s.frame++;
       for (const n of s.pending.values()) if (n > s.mark) { s.busy = s.frame; break; }
       requestAnimationFrame(tick);
     };
     requestAnimationFrame(tick);
     const writes = new Set(), faulted = new Set();
     const post = Worker.prototype.postMessage;
     Worker.prototype.postMessage = function (m, ...rest) {
       try {
         if (m && m.id) s.pending.set(m.id, ++s.seq);
         const list = m && m.type === 'APPLY' && m.argumentList;
         if (list && list[0] && list[0].value === 'thread-api/apply-outliner-ops') {
           writes.add(m.id);
           s.sent++;
           if (s.on) {
             const parsed = JSON.parse(list[1].value);
             const args = parsed[0] === '~#list' ? parsed[1] : parsed;
             if (args.length !== 3) throw new Error('unexpected args: ' + list[1].value);
             args[2] = 1;
             list[1].value = JSON.stringify(parsed);
             faulted.add(m.id);
             s.faulted++;
           }
         }
       } catch (e) { s.error = String(e); }
       s.busy = s.frame;
       return post.call(this, m, ...rest);
     };
     const add = Worker.prototype.addEventListener;
     Worker.prototype.addEventListener = function (type, fn, opts) {
       if (type !== 'message' || typeof fn !== 'function') return add.call(this, type, fn, opts);
       const self = this;
       return add.call(this, type, function (ev) {
         const d = ev.data, id = d && d.id;
         if (id) s.pending.delete(id);
         if (id && writes.delete(id)) {
           s.answered++;
           if (faulted.delete(id) && d.type === 'HANDLER' && d.name === 'throw') s.thrown++;
         }
         s.busy = s.frame;
         return fn.call(self, ev);
       }, opts);
     };
   })();")

(defn- with-fault-script
  [f]
  (.addInitScript (w/get-page) fault-js)
  (pw-page/reload-and-wait-app-ready! "worker-call-reject: the worker's saves can be made to throw")
  (assert/assert-graph-loaded?)
  (f))

(defn- clear-fault
  "However the test ends, the worker saves again: the next test, and the
  graph's validation, need it."
  [f]
  (try
    (f)
    (finally
      (util/page-value "the worker saves again" "() => { window.__e2eFault.on = false; }" nil))))

(use-fixtures :once fixtures/open-page with-fault-script)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph
  clear-fault)

(defn- fault!
  [on?]
  (util/page-value (if on? "the worker's saves throw" "the worker saves again")
                   "(on) => { window.__e2eFault.on = on; }" (boolean on?)))

(defn- fault-state
  []
  (util/page-value "the saves sent, answered, faulted, and the worker's throws"
                   "() => { const s = window.__e2eFault;
                            return { sent: s.sent, answered: s.answered, faulted: s.faulted,
                                     thrown: s.thrown, error: s.error }; }"
                   nil))

(defn- mark!
  "Marks what's sent to a worker from here on for `wait-for-quiet!`."
  []
  (util/page-value "mark what's sent from here on" "() => { const s = window.__e2eFault; s.mark = s.seq; }" nil))

(defn- wait-for-quiet!
  "Waits until every save sent has its reply, every request sent to a
  worker since `mark!` has its reply, and three animation frames have
  passed with no message to or from a worker."
  []
  (util/wait-for-page-fn! "the app quiet: every save answered, no request to a worker on its way, three frames since the last message"
                          "() => { const s = window.__e2eFault;
                                   if (s.answered !== s.sent) return false;
                                   for (const n of s.pending.values()) if (n > s.mark) return false;
                                   return s.frame - s.busy >= 3; }"
                          nil))

(defn- frames!
  "Waits for `n` animation frames."
  [n]
  (let [target (+ n (get (util/page-value "the animation frame now" "() => ({ frame: window.__e2eFault.frame })" nil)
                         "frame"))]
    (util/wait-for-page-fn! (format "%d animation frames" n)
                            "(target) => window.__e2eFault.frame >= target"
                            target)))

(def ^:private state-js
  "The block the editor is on, its text, and the ids of the selected blocks."
  "() => {
     const e = document.querySelector('.editor-wrapper textarea');
     return { editor: e && e.id.startsWith('edit-block-') ? e.id.slice('edit-block-'.length) : null,
              value: e ? e.value : null,
              selected: [...new Set([...document.querySelectorAll('.ls-block.selected[blockid]')]
                                      .map(b => b.getAttribute('blockid')))] };
   }")

(defn- ui-state
  []
  (util/page-value "the editor, its text and the selected blocks" state-js nil))

(defn- ui-is?
  "Waits until the editor, its text and the selected blocks (the keys of
  `want` in `state-js`'s) are `want`. Returns whether they are."
  [what want]
  (util/wait-for-page-fn what
                         (str "(want) => { const s = (" state-js ")();
                                           return Object.keys(want).every((k) => JSON.stringify(s[k]) === JSON.stringify(want[k])); }")
                         want
                         :timeout-ms 10000))

(defn- api-value
  "The value `js`, a function of `arg` returning a promise, resolves to, as
  JSON data. The call goes through the db worker."
  [what js arg]
  (util/page-value (str "start: " what)
                   (str "(arg) => { window.__e2eValue = undefined;
                                    Promise.resolve((" js ")(arg)).then(
                                      (v) => { window.__e2eValue = { value: JSON.stringify(v ?? null) }; },
                                      (e) => { window.__e2eValue = { error: String(e) }; }); }")
                   arg)
  (util/wait-for-page-fn! what "() => window.__e2eValue !== undefined" nil)
  (let [{:strs [value error]} (util/page-value what "() => window.__e2eValue" nil)]
    (when error
      (throw (ex-info (str what " failed: " error) {})))
    (util/page-value what "(s) => JSON.parse(s)" value)))

(defn- db-title
  "The block's title in the UI's db."
  [id]
  (get (api-value "the block" "(id) => window.logseq.api.get_block(id)" id) "title"))

(def ^:private page-block-ids-js
  "The ids of the page's blocks, in the order they show."
  "() => [...document.querySelectorAll('.ls-page-blocks .page-blocks-inner .ls-block[blockid]')].map(b => b.getAttribute('blockid'))")

(defn- block!
  "The page's one block, `title`, saved, and no editor. Returns its id."
  [title]
  (b/new-blocks [title])
  (mark!)
  (util/exit-edit)
  (wait-for-quiet!)
  (let [ids (util/page-value "the page's blocks" page-block-ids-js nil)]
    (is (= 1 (count ids)) "the page's block")
    (is (= title (db-title (first ids))) "the block is saved")
    (first ids)))

(defn- edit-at-end!
  "Edits block `id`, its saved text `saved`, the caret at its end."
  [id saved]
  (w/click (format ".ls-block[blockid=\"%s\"] .block-content" id))
  (util/wait-for-page-fn! "the block edited, its saved text in the editor"
                          "([id, value]) => { const e = document.querySelector('.editor-wrapper textarea');
                                              return !!e && e.id === 'edit-block-' + id && e.value === value; }"
                          [id saved])
  (util/move-cursor-to-end))

(defn- watch-page!
  "Notes, from now on, the app's console messages saying a request to the
  db worker failed (its save-failure log, `:worker-request-failed`), and
  the errors left uncaught in the page. Returns a fn that stops noting and
  returns them: {:failed-logs [...] :uncaught [...]}."
  []
  (let [page (w/get-page)
        failed-logs (atom [])
        uncaught (atom [])
        on-console (reify Consumer
                     (accept [_ msg]
                       (let [text (.text ^ConsoleMessage msg)]
                         (when (string/includes? text "worker-request-failed")
                           (swap! failed-logs conj text)))))
        on-error (reify Consumer
                   (accept [_ error]
                     (swap! uncaught conj (str error))))]
    (.onConsoleMessage page on-console)
    (.onPageError page on-error)
    (fn []
      (.offConsoleMessage page on-console)
      (.offPageError page on-error)
      {:failed-logs @failed-logs :uncaught @uncaught})))

(def ^:private fault-message
  "What `thread-api/apply-outliner-ops` throws on opts 1, in the worker."
  "No protocol method IAssociative.-assoc defined for type number: 1")

(defn- failure-logged
  "Checks the app's logs of the failed saves, `failed-logs`: there's one,
  as for other failed saves (`:worker-request-failed`), and its error is
  the worker's, read back, with the thread-api's name."
  [failed-logs]
  (is (seq failed-logs)
      "the failed save is logged as other failed saves are (:worker-request-failed)")
  (is (every? #(string/includes? % (pr-str fault-message)) failed-logs)
      (str "the error logged is the worker's, its message: " (pr-str (first failed-logs))))
  (is (every? #(string/includes? % ":thread-api :thread-api/apply-outliner-ops") failed-logs)
      "the error logged names the thread-api"))

(deftest a-save-the-worker-throws-on-fails-and-the-same-text-saves-once-it-can
  (testing "Esc's save, the worker throwing on it; typing; Esc again once the worker saves again"
    (let [id (block! "alpha")
          stop-watching! (watch-page!)]
      (edit-at-end! id "alpha")
      (fault! true)
      (util/press-seq " beta" {:delay 10})
      (k/esc)
      (util/wait-for-page-fn! "the save sent, rewritten, and the worker's throw back"
                              "() => window.__e2eFault.thrown >= 1" nil)
      (wait-for-quiet!)
      (frames! 10)
      (let [{:strs [faulted thrown error]} (fault-state)]
        (is (nil? error) "the init script rewrote the save")
        (is (and (pos? faulted) (= faulted thrown)) "the worker threw on each save rewritten"))
      (is (ui-is? "the editor still on the block, its text as typed" {"editor" id "value" "alpha beta" "selected" []})
          (format "the save failed: Esc leaves the editor open on the block, its text as typed (%s)" (pr-str (ui-state))))
      (is (= "alpha" (db-title id)) "the block's text in the db is as it was")

      ;; typing still works, the text as typed: what the editor saves on its
      ;; own (450 ms after the last key) fails as well
      (util/press-seq "x" {:delay 10})
      (is (ui-is? "the key typed in the editor" {"editor" id "value" "alpha betax"})
          (format "a key typed after the failed save is in the editor (%s)" (pr-str (ui-state))))
      (k/backspace)
      (is (ui-is? "the key deleted in the editor" {"editor" id "value" "alpha beta"})
          (format "Backspace after the failed save deletes in the editor (%s)" (pr-str (ui-state))))
      (Thread/sleep 1000)
      (wait-for-quiet!)
      (is (= "alpha" (db-title id)) "the block's text in the db is still as it was")
      (is (= {"editor" id "value" "alpha beta"} (select-keys (ui-state) ["editor" "value"]))
          "the editor is still on the block, its text as typed")

      ;; the worker saves again: leaving the editor saves that same text
      (fault! false)
      (k/esc)
      (is (ui-is? "no editor, the block selected" {"editor" nil "selected" [id]})
          (format "once the worker saves again, Esc saves the block and leaves the editor (%s)" (pr-str (ui-state))))
      (wait-for-quiet!)
      (is (= "alpha beta" (db-title id)) "the text typed is saved")
      (let [{:keys [failed-logs uncaught]} (stop-watching!)]
        (println (format "E2E-NOTE: saves %s; %d :worker-request-failed log(s), the first: %s"
                         (pr-str (fault-state)) (count failed-logs)
                         (some-> (first failed-logs) (subs 0 (min 300 (count (first failed-logs))))
                                 (string/replace #"\s+" " "))))
        (failure-logged failed-logs)
        (is (empty? uncaught) (str "nothing is thrown uncaught in the page: " (pr-str uncaught)))))))

(deftest a-save-from-a-second-tab-the-worker-throws-on-fails-and-saves-once-it-can
  ;; A second tab's db worker sends its requests to the tab holding the db
  ;; (the first one), whose worker runs them and answers: the thread-api
  ;; throwing there is answered too, as the error. The two tabs are in a
  ;; context of their own, as `multi-tabs-basic-test`'s.
  (testing "a second tab's Esc save, the worker throwing on it; Esc again once the worker saves again"
    (let [ctx (.newContext (.browser (.context (w/get-page))))]
      (try
        (settings/install-init-script! ctx)
        (.addInitScript ctx fault-js)
        (let [tab1 (.newPage ctx)
              tab2 (.newPage ctx)
              [id title] (w/with-page tab1
                           (pw-page/goto-and-wait-app-ready! (pw-page/get-test-url nil) "worker-call-reject: the first tab")
                           (assert/assert-graph-loaded?)
                           (fixtures/create-page)
                           [(block! "alpha")
                            (get (api-value "the page" "() => window.logseq.api.get_current_page()" nil) "title")])]
          (w/with-page tab2
            (pw-page/goto-and-wait-app-ready! (pw-page/get-test-url nil) "worker-call-reject: a second tab")
            (assert/assert-graph-loaded?)
            (page/goto-page title)
            (mark!)
            (let [stop-watching! (watch-page!)]
              (edit-at-end! id "alpha")
              (fault! true)
              (util/press-seq " beta" {:delay 10})
              (k/esc)
              (when (is (util/wait-for-page-fn "the save sent, rewritten, and the worker's throw back"
                                               "() => window.__e2eFault.thrown >= 1" nil
                                               :timeout-ms 15000)
                        "the tab holding the db answers the save: the worker's throw")
                (wait-for-quiet!)
                (frames! 10)
                (let [{:strs [faulted thrown error]} (fault-state)]
                  (is (nil? error) "the init script rewrote the save")
                  (is (and (pos? faulted) (= faulted thrown)) "the worker threw on each save rewritten"))
                (is (ui-is? "the editor still on the block, its text as typed" {"editor" id "value" "alpha beta" "selected" []})
                    (format "the save failed: Esc leaves the editor open on the block, its text as typed (%s)" (pr-str (ui-state))))
                (is (= "alpha" (db-title id)) "the block's text in the db is as it was")
                (fault! false)
                (k/esc)
                (is (ui-is? "no editor, the block selected" {"editor" nil "selected" [id]})
                    (format "once the worker saves again, Esc saves the block and leaves the editor (%s)" (pr-str (ui-state))))
                (wait-for-quiet!)
                (is (= "alpha beta" (db-title id)) "the text typed is saved")
                (let [{:keys [failed-logs uncaught]} (stop-watching!)]
                  (println (format "E2E-NOTE: second tab: saves %s; %d :worker-request-failed log(s)"
                                   (pr-str (fault-state)) (count failed-logs)))
                  (failure-logged failed-logs)
                  (is (empty? uncaught) (str "nothing is thrown uncaught in the page: " (pr-str uncaught)))))))
          (w/with-page tab1
            (is (= "alpha beta" (db-title id)) "the first tab has the text saved")))
        (finally
          (.close ctx))))))
