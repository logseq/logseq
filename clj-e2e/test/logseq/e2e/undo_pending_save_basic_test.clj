(ns logseq.e2e.undo-pending-save-basic-test
  "Undo (Ctrl+Z) and redo (Ctrl+Shift+Z) pressed while a way out of the
  editor waits on the block's save, text typed in the editor meanwhile: as
  had the save been quick. The fast-save control is the spec: the same
  keys, the save quick, Esc leaves the editor at once, and what's typed
  after goes nowhere; Ctrl+Z then undoes the block's save. So, the save
  held, the undo waits for it, the text typed meanwhile isn't saved (the
  undo wins over it), and the undo undoes the block's save; two or three
  of them undo as many steps, none swallowed or doubled; a redo redoes the
  last. Text typed after Ctrl+Z, the reply still held, is kept: with the
  save quick, it's typed in the editor the undo opens, then saved; so, once
  the undo is done, it's typed again in that editor and saved, the same
  steps in the history, when it's text typed, or deleted with Backspace,
  at the caret. Anything else typed after Ctrl+Z (a selection replaced, a
  paste, an IME composition, a pair the editor puts in) the editor might
  do otherwise there: the editor's text is kept as typed, and saved, a
  step of its own. The editor stays usable while the save is held, and
  nothing is undone until it's in. Should that save fail (the db worker
  throwing on it), the undo isn't done, nor any key pressed meanwhile, as
  with the save quick, failing: the editor keeps its text as typed, what's
  typed after the keys too, the failure is logged as a failed save's, and
  the history is as it was, Ctrl+Z and Ctrl+Shift+Z doing what they do
  once the worker saves again. These tests hold the db worker's replies to
  the saves of a block's text, as a busy worker would be late with them,
  and make the worker throw on saves, as `worker-call-reject-basic-test`
  does. (The harness is `leave-paths-rest-save-reply-basic-test`'s.)"
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.playwright-page :as pw-page]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import [com.google.gson JsonObject]
           [com.microsoft.playwright ConsoleMessage Keyboard$TypeOptions]
           [java.util.function Consumer]))

(def ^:private hold-replies-js
  "Init script: counts the app's requests to the db worker to apply outliner
  ops, and their replies. It holds those replies, in order, while
  `window.__e2eReplies.hold` is true, until `release()`; with `saves` set,
  only those to the requests that save a block's text (`save-block`).
  Every other message goes through, including the worker's broadcast of a
  transaction, which puts it in the UI's db and comes before its reply. It
  also notes every message to and from a worker by animation frame
  (`frame`, `busy`), and every request still waiting for its reply
  (`pending`, numbered), for `wait-for-quiet!`. (As in
  `leave-edit-save-reply-basic-test`.) While `fault` is set (true, or a
  string), it rewrites each such request's args (a transit list: repo,
  ops, opts), all of them or those that include that string, with opts 1,
  not a map: the thread-api throws on them, in the worker (`faulted`), and
  the worker's reply, held as any other, is that throw (`thrown`). (As in
  `worker-call-reject-basic-test`.) With `requests` set, until
  `release()`, it holds those requests themselves, in order, before the
  worker has them, as a worker busy with others would be late to start on
  them: the UI's db doesn't have their transactions yet either."
  "(() => {
     const s = window.__e2eReplies = { hold: false, saves: false, requests: false, heldRequests: [],
                                       fault: null, sent: 0, delivered: 0, held: [],
                                       faulted: 0, thrown: 0, error: null,
                                       frame: 0, busy: 0, seq: 0, mark: 0, pending: new Map() };
     const tick = () => {
       s.frame++;
       for (const n of s.pending.values()) if (n > s.mark) { s.busy = s.frame; break; }
       requestAnimationFrame(tick);
     };
     requestAnimationFrame(tick);
     const ids = new Map();
     const post = Worker.prototype.postMessage;
     Worker.prototype.postMessage = function (m, ...rest) {
       try {
         if (m && m.id) s.pending.set(m.id, ++s.seq);
         const args = m && m.type === 'APPLY' ? JSON.stringify(m.argumentList || []) : '';
         if (args.includes('thread-api/apply-outliner-ops')) {
           const op = { save: args.includes('save-block'), faulted: false };
           ids.set(m.id, op);
           s.sent++;
           if (s.fault === true || (typeof s.fault === 'string' && args.includes(s.fault))) {
             const list = m.argumentList;
             if (list[0].value !== 'thread-api/apply-outliner-ops') throw new Error('unexpected request: ' + args);
             const parsed = JSON.parse(list[1].value);
             const opArgs = parsed[0] === '~#list' ? parsed[1] : parsed;
             if (opArgs.length !== 3) throw new Error('unexpected args: ' + list[1].value);
             opArgs[2] = 1;
             list[1].value = JSON.stringify(parsed);
             op.faulted = true;
             s.faulted++;
           }
           if (s.requests) {
             const self = this;
             s.heldRequests.push(() => post.call(self, m, ...rest));
             s.busy = s.frame;
             return;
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
         const id = ev.data && ev.data.id;
         const call = () => { s.pending.delete(id); s.busy = s.frame; fn.call(self, ev); };
         if (!id || !ids.has(id)) return call();
         const op = ids.get(id), d = ev.data;
         const deliver = () => {
           if (ids.delete(id)) {
             s.delivered++;
             if (op.faulted && d.type === 'HANDLER' && d.name === 'throw') s.thrown++;
           }
           call();
         };
         if (s.hold && (!s.saves || op.save)) s.held.push(deliver); else deliver();
       }, opts);
     };
     s.release = () => { s.hold = false; s.saves = false; s.requests = false; s.mark = s.seq;
                         for (const deliver of s.held.splice(0)) deliver();
                         for (const send of s.heldRequests.splice(0)) send(); };
   })();")

(defn- with-held-replies
  [f]
  (.addInitScript (w/get-page) hold-replies-js)
  (pw-page/reload-and-wait-app-ready! "undo-pending-save: worker replies that can be held")
  (assert/assert-graph-loaded?)
  (f))

(defn- release-held-replies
  "However the test ends, the worker saves again, and what's held goes
  through: the next test's page, and the graph's validation, need the db
  worker."
  [f]
  (try
    (f)
    (finally
      (util/page-value "the worker saves again, and release what's held"
                       "() => { const s = window.__e2eReplies; s.fault = null; s.release(); }" nil))))

(defn- undo-history-empty
  "Each test begins with a db worker of its own, its undo history empty:
  the worker keeps 250 steps at most, and past that drops the newest half
  (`frontend.worker.undo-redo/conj-op`), so a Ctrl+Z in a test, after the
  steps of the tests before it, would undo a step taken long before."
  [f]
  (pw-page/reload-and-wait-app-ready! "undo-pending-save: a db worker of its own, its undo history empty")
  (assert/assert-graph-loaded?)
  (f))

(use-fixtures :once fixtures/open-page with-held-replies)

(use-fixtures :each
  undo-history-empty
  fixtures/new-logseq-page
  fixtures/validate-graph
  release-held-replies)

;; ---------------------------------------------------------------------------
;; The app's state

(def ^:private state-js
  "The block the editor is on, its text and caret, the editor's menus open
  (`data-editor-popup-ref`), the ids of the selected blocks in the order
  they show (not counting those inside another selected block), and
  whether a dialog is open."
  "() => {
     const e = document.querySelector('.editor-wrapper textarea');
     const selected = [...document.querySelectorAll('.ls-block.selected[blockid]')]
       .filter(b => !b.parentElement.closest('.ls-block.selected'))
       .map(b => b.getAttribute('blockid'));
     const menus = [...document.querySelectorAll('[data-editor-popup-ref]')]
       .filter((m) => m.getAttribute('data-state') !== 'closed')
       .map((m) => m.getAttribute('data-editor-popup-ref'));
     return { editor: e && e.id.startsWith('edit-block-') ? e.id.slice('edit-block-'.length) : null,
              value: e ? e.value : null,
              caret: e ? e.selectionStart : null,
              menus,
              selected: [...new Set(selected)],
              dialog: !!document.querySelector('[role=dialog][data-state=open]') };
   }")

(defn- ui-state
  []
  (util/page-value "the editor, its menus and the selected blocks" state-js nil))

(def ^:private page-block-ids-js
  "The ids of the page's blocks, in the order they show."
  "() => [...document.querySelectorAll('.ls-page-blocks .page-blocks-inner .ls-block[blockid]')].map(b => b.getAttribute('blockid'))")

(defn- replies
  "What the app sent the db worker to apply outliner ops, and the replies
  delivered to it."
  []
  (util/page-value "outliner ops sent and answered"
                   "() => { const s = window.__e2eReplies;
                            return { sent: s.sent, delivered: s.delivered, held: s.held.length }; }"
                   nil))

(defn- mark!
  "Marks what's sent from here on for `wait-for-quiet!`, and holds the db
  worker's replies to outliner ops from here on with `hold`: :all, or
  :saves, those to the saves of a block's text only; or, with :requests,
  the app's requests to apply them."
  [hold]
  (util/page-value "mark what's sent from here on, and hold the db worker's replies, or the requests, if asked"
                   "(hold) => { const s = window.__e2eReplies; s.mark = s.seq;
                                if (hold === 'requests') s.requests = true;
                                else if (hold) { s.hold = true; s.saves = hold === 'saves'; } }"
                   (some-> hold name)))

(defn- release!
  []
  (util/page-value "release the held replies"
                   "() => { setTimeout(() => window.__e2eReplies.release(), 0); }" nil))

(defn- wait-for-quiet!
  "Waits until every outliner op the app sent has its reply, every request
  the app sent a worker since the held replies were let through has its
  reply, and three animation frames have passed with no message to or from
  a worker."
  []
  (util/wait-for-page-fn! "the app quiet: every outliner op answered, no request to a worker on its way, three frames since the last message"
                          "() => { const s = window.__e2eReplies;
                                   if (s.hold || s.held.length > 0 || s.heldRequests.length > 0 || s.delivered !== s.sent) return false;
                                   for (const n of s.pending.values()) if (n > s.mark) return false;
                                   return s.frame - s.busy >= 3; }"
                          nil))

(defn- frames!
  "Waits for `n` animation frames: what the keys pressed before changed is
  rendered by then."
  [n]
  (let [target (+ n (get (util/page-value "the animation frame now" "() => ({ frame: window.__e2eReplies.frame })" nil)
                         "frame"))]
    (util/wait-for-page-fn! (format "%d animation frames" n)
                            "(target) => window.__e2eReplies.frame >= target"
                            target)))

(defn- held!
  "Waits until a reply is held, the db worker's to what the command sent,
  or the request itself, and the editor is still on block `id`, its text
  `value`."
  [id value]
  (util/wait-for-page-fn! "a reply, or a request, held"
                          "() => window.__e2eReplies.held.length > 0 || window.__e2eReplies.heldRequests.length > 0" nil)
  (frames! 3)
  (is (= {"editor" id "value" value} (select-keys (ui-state) ["editor" "value"]))
      "while the reply is held, the editor is still on the block, its text as typed"))

(defn- api-value
  "The value `js`, a function of `arg` returning a promise, resolves to, as
  JSON data. The call goes through the db worker, after every call the app
  made to it before."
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

(defn- db-block
  "Block `id` in the UI's db, its page refs by name."
  [id]
  (api-value "the block" "(id) => window.logseq.api.get_block(id)" id))

(defn- db-title
  [id]
  (get (db-block id) "title"))

(defn- blocks!
  "The page's blocks with `titles`, saved, and no editor. Returns their ids,
  in the order they show."
  [titles]
  (b/new-blocks titles)
  (mark! nil)
  ;; Esc saves the last block
  (util/exit-edit)
  (wait-for-quiet!)
  (let [ids (util/page-value "the page's blocks" page-block-ids-js nil)]
    (is (= (count titles) (count ids)) "the page's blocks")
    ids))

(defn- edit-at-end!
  "Edits block `id`, its saved text `saved`, the caret at its end."
  [id saved]
  (w/click (format ".ls-block[blockid=\"%s\"] .block-content" id))
  (util/wait-for-page-fn! "the block edited, its saved text in the editor"
                          "([id, value]) => { const e = document.querySelector('.editor-wrapper textarea');
                                              return !!e && e.id === 'edit-block-' + id && e.value === value; }"
                          [id saved])
  (util/move-cursor-to-end))

;; ---------------------------------------------------------------------------
;; The history, and the keys

(defn- saved-step!
  "Edits block `id`, its saved text `saved`, types `more` at its end, and
  leaves with Esc, which saves it: a step of its own in the history."
  [id saved more]
  (edit-at-end! id saved)
  (util/press-seq more {:delay 10})
  (mark! nil)
  (util/exit-edit)
  (wait-for-quiet!))

(defn- history!
  "Blocks alpha and beta, beta saved as \"beta\", then \"beta one\", then
  \"beta one two\", each its own step. Returns their ids."
  []
  (let [[a b] (blocks! ["alpha" "beta"])]
    (saved-step! b "beta" " one")
    (saved-step! b "beta one" " two")
    [a b]))

(defn- type!
  "Types `text` wherever the focus is: in the editor, if it has it, or
  nowhere."
  [text]
  (.type (.keyboard (w/get-page)) text (.setDelay (Keyboard$TypeOptions.) 10)))

(defn- presses!
  "Presses `key` `n` times, apart as a person would: undo and redo are
  debounced (20 ms), keys closer than that are one."
  [key n]
  (dotimes [_ n]
    (k/press key {:delay 20})
    (frames! 6)))

(defn- settled!
  []
  (wait-for-quiet!)
  (frames! 10)
  (wait-for-quiet!))

(defn- observed
  "Block beta's saved text, the block the editor is on, its text and
  caret, the blocks selected: alpha's and beta's ids named."
  [[a b]]
  (let [named #(get {a "alpha" b "beta"} % %)
        {:strs [editor value caret selected]} (ui-state)]
    {"title" (db-title b)
     "editor" (named editor)
     "value" value
     "caret" caret
     "selected" (mapv named selected)}))

(defn- saved!
  "Waits, five seconds at most, until the text in the editor, if one's
  open, is saved: as the editor saves it on its own, 450 ms after the last
  key."
  []
  (loop [n 50]
    (let [{:strs [editor value]} (ui-state)]
      (when (and (pos? n) editor (not= (string/trim value) (db-title editor)))
        (Thread/sleep 100)
        (recur (dec n)))))
  (settled!))

(defn- esc-then!
  "From the history (`history!`), edits beta, types \" three\" and presses
  Esc, which saves it, then leaves the editor; then does `steps`, each
  text typed, `[key n]`, a key pressed `n` times, or a function, called.
  With `held?`, the reply to Esc's save held until then: the editor is
  still open, the text typed in it (`while-held`, by default the texts of
  `steps` after beta's), the keys pressed there; without, each key's undo
  or redo done before the next step. Returns what's observed once all is
  in and the editor's text saved, then after each of `then` (each text
  typed, or `[key n]` pressed), and the blocks' ids."
  [held? steps & [then while-held]]
  (let [ids (history!)
        [_a b] ids]
    (edit-at-end! b "beta one two")
    (util/press-seq " three" {:delay 10})
    (mark! (when held? :saves))
    (k/esc)
    (if held?
      (held! b "beta one two three")
      (settled!))
    (doseq [step steps]
      (cond
        (string? step) (type! step)
        (fn? step) (step)
        :else (let [[key n] step] (presses! key n)))
      ;; the save quick, the undo is done at once: what's typed next is
      ;; typed after it (on a busy machine, the undo's own reply is late,
      ;; and the keys typed meanwhile go to the editor it replaces)
      (when-not (or held? (string? step))
        (settled!)))
    (when held?
      (frames! 10)
      (is (= "beta one two three" (db-title b)) "while the save's reply is held, nothing is undone")
      (is (= {"editor" b "value" (or while-held (apply str "beta one two three" (filter string? steps)))}
             (select-keys (ui-state) ["editor" "value"]))
          "while the save's reply is held, the editor is still open, all the text typed in it")
      (release!))
    (settled!)
    (saved!)
    (let [first-seen (observed ids)]
      {:ids ids
       :seen (into [first-seen]
                   (for [step then]
                     (do (if (string? step)
                           (type! step)
                           (let [[key n] step] (presses! key n)))
                         (settled!)
                         (saved!)
                         (observed ids))))})))

(def ^:private undo "ControlOrMeta+z")
(def ^:private redo "ControlOrMeta+Shift+z")

(defn- same-as-the-fast-save!
  "Runs `esc-then!`, \"fresh\" typed after Esc, then `keys` pressed (each
  `[key n]`), or with `:steps`, those steps, with the save quick, the
  control, then with its reply held; checks both see the same, and that
  the control saw `want` (each of what's observed, in turn: its title, and
  the block the editor is on; and its text, if `want` has it). The
  editor's text while the reply is held: `while-held`, if given (see
  `esc-then!`)."
  ([keys then want]
   (same-as-the-fast-save! (cons "fresh" keys) then want :steps))
  ([steps then want _]
   (same-as-the-fast-save! steps then want :steps nil))
  ([steps then want _ while-held]
   (let [control (:seen (esc-then! false steps then))
         ;; on a page of its own
         _ (fixtures/create-page)
         held (:seen (esc-then! true steps then while-held))]
     (is (= want (mapv #(select-keys %1 (keys %2)) control want))
         (format "the control, the save quick (%s)" (pr-str control)))
     (is (= (count want) (count control)) "the control: as much observed as wanted")
     (is (= control held)
         (format "the save's reply held, the same keys do what they do with the save quick (%s)"
                 (pr-str held))))))

;; ---------------------------------------------------------------------------
;; Esc, which leaves no editor: what's typed after it goes nowhere with the
;; save quick, and the undo undoes the block's save

(deftest esc-then-typing-then-an-undo-while-the-save-reply-is-held-is-as-with-the-save-quick
  (testing "Esc, typing, Ctrl+Z, before the save's reply; then Ctrl+Shift+Z"
    (same-as-the-fast-save! [[undo 1]] [[redo 1]]
                            [{"title" "beta one two" "editor" "beta"}
                             {"title" "beta one two three" "editor" "beta"}])))

(deftest esc-then-typing-then-two-undos-while-the-save-reply-is-held-are-as-with-the-save-quick
  (testing "Esc, typing, Ctrl+Z twice, before the save's reply; then Ctrl+Shift+Z"
    (same-as-the-fast-save! [[undo 2]] [[redo 1]]
                            [{"title" "beta one" "editor" "beta"}
                             {"title" "beta one two" "editor" "beta"}])))

(deftest esc-then-typing-then-three-undos-while-the-save-reply-is-held-are-as-with-the-save-quick
  (testing "Esc, typing, Ctrl+Z three times, before the save's reply; then Ctrl+Shift+Z twice"
    (same-as-the-fast-save! [[undo 3]] [[redo 1] [redo 1]]
                            [{"title" "beta" "editor" "beta"}
                             {"title" "beta one" "editor" "beta"}
                             {"title" "beta one two" "editor" "beta"}])))

(deftest esc-then-typing-then-an-undo-and-a-redo-while-the-save-reply-is-held-are-as-with-the-save-quick
  (testing "Esc, typing, Ctrl+Z, Ctrl+Shift+Z, before the save's reply"
    (same-as-the-fast-save! [[undo 1] [redo 1]] []
                            [{"title" "beta one two three" "editor" "beta"}])))

;; ---------------------------------------------------------------------------
;; Text typed after Ctrl+Z, the save's reply held: with the save quick, the
;; undo is done at once, and that text is typed in the editor it opens,
;; then saved as typed text is (450 ms after the last key). So, the reply
;; held, it's kept: once the undo is done, it's in the editor the undo
;; opens, where it would have been typed, and saved, the same steps in the
;; history (only the text typed before Ctrl+Z goes, as above)

(deftest esc-then-an-undo-then-typing-while-the-save-reply-is-held-keeps-the-text-typed-after-the-undo
  (testing "Esc, typing, Ctrl+Z, typing, before the save's reply; then Ctrl+Z, Ctrl+Shift+Z"
    (same-as-the-fast-save! ["fresh" [undo 1] " kept"] [[undo 1] [redo 1]]
                            [{"title" "beta one two kept" "editor" "beta" "value" "beta one two kept"}
                             {"title" "beta one two" "editor" "beta" "value" "beta one two"}
                             {"title" "beta one two kept" "editor" "beta" "value" "beta one two kept"}]
                            :steps)))

(deftest esc-then-two-undos-then-typing-while-the-save-reply-is-held-keeps-the-text-typed-after-them
  (testing "Esc, typing, Ctrl+Z twice, typing, before the save's reply; then Ctrl+Z, Ctrl+Shift+Z"
    (same-as-the-fast-save! ["fresh" [undo 2] " kept"] [[undo 1] [redo 1]]
                            [{"title" "beta one kept" "editor" "beta" "value" "beta one kept"}
                             {"title" "beta one" "editor" "beta" "value" "beta one"}
                             {"title" "beta one kept" "editor" "beta" "value" "beta one kept"}]
                            :steps)))

(deftest esc-then-undos-each-then-typing-while-the-save-reply-is-held-keep-the-text-typed-after-each
  (testing "Esc, typing, Ctrl+Z, typing, Ctrl+Z, typing, before the save's reply; then Ctrl+Z, Ctrl+Shift+Z"
    ;; with the save quick, the second Ctrl+Z saves the text typed after the
    ;; first, a step of its own, and undoes that
    (same-as-the-fast-save! ["fresh" [undo 1] " one" [undo 1] " kept"] [[undo 1] [redo 1] [redo 1]]
                            [{"title" "beta one two kept" "editor" "beta" "value" "beta one two kept"}
                             {"title" "beta one two" "editor" "beta" "value" "beta one two"}
                             {"title" "beta one two kept" "editor" "beta" "value" "beta one two kept"}
                             {"title" "beta one two kept" "editor" "beta" "value" "beta one two kept"}]
                            :steps)))

(deftest esc-then-an-undo-then-typing-while-the-save-reply-is-held-keeps-it-nothing-typed-before
  (testing "Esc, Ctrl+Z, typing, before the save's reply"
    (same-as-the-fast-save! [[undo 1] " kept"] [[undo 1]]
                            [{"title" "beta one two kept" "editor" "beta" "value" "beta one two kept"}
                             {"title" "beta one two" "editor" "beta" "value" "beta one two"}]
                            :steps)))

(deftest esc-then-an-undo-and-a-redo-then-typing-while-the-save-reply-is-held-keeps-the-text-typed-after-them
  (testing "Esc, typing, Ctrl+Z, Ctrl+Shift+Z, typing, before the save's reply; then Ctrl+Z"
    (same-as-the-fast-save! ["fresh" [undo 1] [redo 1] " kept"] [[undo 1]]
                            [{"title" "beta one two three kept" "editor" "beta" "value" "beta one two three kept"}
                             {"title" "beta one two three" "editor" "beta" "value" "beta one two three"}]
                            :steps)))

;; ---------------------------------------------------------------------------
;; What's typed after Ctrl+Z, the reply held, that the editor the undo
;; opens might do otherwise (a selection replaced, a paste, an IME
;; composition, a pair put in, a key other than a character or Backspace)
;; isn't typed again there: the editor's text is kept as typed, in its
;; block, the caret where it was, and saved, a step of its own. All of the
;; text replaced, that's the control's text; typed at the caret, it's the
;; text as typed, what the undo took out in it, and Ctrl+Z then undoes
;; that save, as with the save quick it undoes the typing's. Text typed,
;; or deleted with Backspace, at the caret, nothing else, is typed again in
;; the editor the undo opens, as above: emoji, and Backspace there, too;
;; the spaces typed last kept, to type next to

(def ^:private select-all ["ControlOrMeta+a" 1])

(def ^:private clipboard-holds-js
  "True once the system clipboard reads `want` (as `logseq.e2e.block`'s)."
  "(want) => {
     navigator.clipboard.readText().then(t => { window.__e2eClipboard = t; }, () => {});
     return window.__e2eClipboard === want;
   }")

(defn- pasted
  "A step: puts `text` in the clipboard, pastes it in the editor with
  Ctrl+V, and waits for the editor to hold it (the app reads the clipboard
  async)."
  [text]
  (fn []
    (util/page-value "the clipboard: forget the read before, and write"
                     "(t) => { window.__e2eClipboard = undefined; return navigator.clipboard.writeText(t); }"
                     text)
    (util/wait-for-page-fn! (format "the clipboard holds %s" text) clipboard-holds-js text)
    (b/paste)
    (util/wait-for-page-fn! (format "the editor holds %s, pasted" text)
                            "(t) => { const e = document.querySelector('.editor-wrapper textarea');
                                      return !!e && e.value.includes(t); }"
                            text)))

(defn- ime-typed
  "A step: an IME composes `composing` in the editor, then commits
  `committed`."
  [composing committed]
  (fn []
    (let [cdp (.newCDPSession (.context (w/get-page)) (w/get-page))]
      (.send cdp "Input.imeSetComposition"
             (doto (JsonObject.)
               (.addProperty "text" ^String composing)
               (.addProperty "selectionStart" (int (count composing)))
               (.addProperty "selectionEnd" (int (count composing)))))
      (frames! 3)
      (.send cdp "Input.insertText" (doto (JsonObject.) (.addProperty "text" ^String committed)))
      (frames! 3)
      (.detach cdp))))

(defn- seen-both
  "Runs `esc-then!` with `steps` and `then`, the save quick, the control,
  then its reply held, the editor's text `while-held` meanwhile: what each
  observed."
  [steps then while-held]
  (let [control (:seen (esc-then! false steps then))
        ;; on a page of its own
        _ (fixtures/create-page)
        held (:seen (esc-then! true steps then while-held))]
    {:control control :held held}))

(deftest esc-then-an-undo-then-all-the-text-replaced-while-the-save-reply-is-held-keeps-it-as-typed
  (testing "Esc, Ctrl+Z, Ctrl+A, the same text typed again, before the save's reply; then Ctrl+Z, Ctrl+Shift+Z"
    ;; the text in the editor is the same as when Ctrl+Z was pressed, but
    ;; typed after it: with the save quick, it replaces the undone text
    (let [{:keys [control held]} (seen-both [[undo 1] select-all "beta one two three"] [[undo 1] [redo 1]]
                                            "beta one two three")]
      (is (= [{"title" "beta one two three" "editor" "beta" "value" "beta one two three"}
              {"title" "beta one two" "editor" "beta" "value" "beta one two"}
              {"title" "beta one two three" "editor" "beta" "value" "beta one two three"}]
             (mapv #(select-keys % ["title" "editor" "value"]) control))
          (format "the control, the save quick (%s)" (pr-str control)))
      (is (= control held)
          (format "the save's reply held, the text typed after Ctrl+Z kept, as with the save quick (%s)"
                  (pr-str held))))))

(defn- kept-as-typed!
  "`seen-both` for `steps` typed after Ctrl+Z, then Ctrl+Z: checks the
  control saw `control-want` then the undone text, and with the reply
  held, the editor's text as typed, `as-typed`, in the editor and saved,
  the caret at its end; then the same as the control (Ctrl+Z undoes the
  save of that text, as it undoes the control's)."
  [steps as-typed control-want]
  (let [{:keys [control held]} (seen-both (into [[undo 1]] steps) [[undo 1]] as-typed)
        text #(select-keys % ["title" "editor" "value"])]
    (is (= [{"title" control-want "editor" "beta" "value" control-want}
            {"title" "beta one two" "editor" "beta" "value" "beta one two"}]
           (mapv text control))
        (format "the control, the save quick (%s)" (pr-str control)))
    (is (= {"title" as-typed "editor" "beta" "value" as-typed "caret" (count as-typed)}
           (select-keys (first held) ["title" "editor" "value" "caret"]))
        (format "the save's reply held: the text typed after Ctrl+Z kept as typed, in the editor and saved (%s)"
                (pr-str held)))
    (is (= (mapv text (rest control)) (mapv text (rest held)))
        "then Ctrl+Z undoes the save of that text, as with the save quick")))

(deftest esc-then-an-undo-then-a-paste-while-the-save-reply-is-held-keeps-it-as-typed
  (testing "Esc, Ctrl+Z, Ctrl+A, a paste, before the save's reply: as with the save quick"
    (let [{:keys [control held]} (seen-both [[undo 1] select-all (pasted "pasted words")] [[undo 1]]
                                            "pasted words")]
      (is (= [{"title" "pasted words" "editor" "beta" "value" "pasted words"}
              {"title" "beta one two" "editor" "beta" "value" "beta one two"}]
             (mapv #(select-keys % ["title" "editor" "value"]) control))
          (format "the control, the save quick (%s)" (pr-str control)))
      (is (= control held) (format "the save's reply held: as with the save quick (%s)" (pr-str held)))))
  ;; on a page of its own
  (fixtures/create-page)
  (testing "Esc, Ctrl+Z, a space and a paste at the caret, before the save's reply: kept as typed"
    (kept-as-typed! [" " (pasted "pasted")] "beta one two three pasted" "beta one two pasted")))

(deftest esc-then-an-undo-then-an-ime-composition-while-the-save-reply-is-held-keeps-it-as-typed
  (testing "Esc, Ctrl+Z, Ctrl+A, an IME composition, before the save's reply: as with the save quick"
    (let [{:keys [control held]} (seen-both [[undo 1] select-all (ime-typed "にほん" "日本")] [[undo 1]]
                                            "日本")]
      (is (= [{"title" "日本" "editor" "beta" "value" "日本"}
              {"title" "beta one two" "editor" "beta" "value" "beta one two"}]
             (mapv #(select-keys % ["title" "editor" "value"]) control))
          (format "the control, the save quick (%s)" (pr-str control)))
      (is (= control held) (format "the save's reply held: as with the save quick (%s)" (pr-str held)))))
  ;; on a page of its own
  (fixtures/create-page)
  (testing "Esc, Ctrl+Z, an IME composition at the caret, before the save's reply: kept as typed"
    (kept-as-typed! [(ime-typed "にほん" "日本")] "beta one two three日本" "beta one two日本")))

(deftest esc-then-an-undo-then-a-pair-typed-while-the-save-reply-is-held-keeps-it-as-typed
  (testing "Esc, Ctrl+Z, Ctrl+A, Backspace, \"(x\", the editor putting in the pair, before the save's reply: as with the save quick"
    ;; (no Ctrl+Z after: the control, on a busy machine, may save the
    ;; empty block a step of its own before the pair's typed)
    (let [{:keys [control held]} (seen-both [[undo 1] select-all ["Backspace" 1] "(x"] []
                                            "(x)")]
      (is (= [{"title" "(x)" "editor" "beta" "value" "(x)" "caret" 2}]
             (mapv #(select-keys % ["title" "editor" "value" "caret"]) control))
          (format "the control, the save quick (%s)" (pr-str control)))
      (is (= control held) (format "the save's reply held: as with the save quick (%s)" (pr-str held)))))
  ;; on a page of its own
  (fixtures/create-page)
  (testing "Esc, Ctrl+Z, \" (x\" at the caret, before the save's reply: kept as typed"
    (let [{:keys [control held]} (seen-both [[undo 1] " (x"] [[undo 1]] "beta one two three (x)")]
      (is (= {"title" "beta one two (x)" "editor" "beta" "value" "beta one two (x)"}
             (select-keys (first control) ["title" "editor" "value"]))
          (format "the control, the save quick (%s)" (pr-str control)))
      (is (= {"title" "beta one two three (x)" "editor" "beta" "value" "beta one two three (x)"
              "caret" (dec (count "beta one two three (x)"))}
             (select-keys (first held) ["title" "editor" "value" "caret"]))
          (format "the save's reply held: kept as typed, the caret where it was (%s)" (pr-str held)))
      (is (= (map #(select-keys % ["title" "editor" "value"]) (rest control))
             (map #(select-keys % ["title" "editor" "value"]) (rest held)))
          "then Ctrl+Z undoes the save of that text, as with the save quick"))))

(deftest esc-then-an-undo-then-emoji-and-backspace-while-the-save-reply-is-held-are-typed-again-as-with-the-save-quick
  (testing "Esc, Ctrl+Z, \" ok 😀👍\", Backspace, before the save's reply; then Ctrl+Z"
    (same-as-the-fast-save! [[undo 1] " ok 😀👍" ["Backspace" 1]] [[undo 1]]
                            [{"title" "beta one two ok 😀" "editor" "beta" "value" "beta one two ok 😀"}
                             {"title" "beta one two" "editor" "beta" "value" "beta one two"}]
                            :steps "beta one two three ok 😀")))

(deftest esc-then-an-undo-then-backspace-past-the-caret-and-typing-while-the-save-reply-is-held-are-typed-again-as-with-the-save-quick
  (testing "Esc, Ctrl+Z, Backspace twice, \" kept \", before the save's reply; then \"x\" typed, Ctrl+Z"
    ;; Backspace deletes the text the undo leaves before the caret, and the
    ;; space typed last is there to type next to
    (same-as-the-fast-save! [[undo 1] ["Backspace" 2] " kept "] ["x" [undo 1]]
                            [{"title" "beta one t kept" "editor" "beta" "value" "beta one t kept "}
                             {"title" "beta one t kept x" "editor" "beta" "value" "beta one t kept x"}
                             {"title" "beta one t kept" "editor" "beta"}]
                            :steps "beta one two thr kept ")))

;; ---------------------------------------------------------------------------
;; No hang: the undo waits for the save's reply, the editor usable meanwhile

(deftest an-undo-waits-for-the-held-save-reply-the-editor-usable-meanwhile
  (testing "Esc, typing, Ctrl+Z, the save's reply held a while"
    (let [[_a b] (history!)]
      (edit-at-end! b "beta one two")
      (util/press-seq " three" {:delay 10})
      (mark! :saves)
      (k/esc)
      (held! b "beta one two three")
      (let [held (get (replies) "held")]
        (type! "fresh")
        (presses! undo 1)
        ;; a while, longer than the editor waits to save on its own
        (frames! 60)
        (is (= "beta one two three" (db-title b)) "nothing undone while the save's reply is held")
        (type! "x")
        ;; longer than the editor waits to save on its own again
        (frames! 40)
        (is (= {"editor" b "value" "beta one two threefreshx"} (select-keys (ui-state) ["editor" "value"]))
            "the editor still open and usable, what's typed in it")
        (is (= held (get (replies) "held"))
            "what's typed after Ctrl+Z isn't saved on its own meanwhile: the undo is first")
        (k/press "Backspace")
        (frames! 3)
        (is (= held (get (replies) "held")) "only the Esc's save waits, nothing saved meanwhile"))
      (release!)
      (settled!)
      (is (= {"title" "beta one two" "editor" "beta" "value" "beta one two"}
             (select-keys (observed [nil b]) ["title" "editor" "value"]))
          "once the reply is in, the undo undoes the block's save"))))

;; ---------------------------------------------------------------------------
;; ArrowUp, which keeps an editor: with the save quick, what's typed after
;; it is in the block above, saved as a step of its own when Ctrl+Z is
;; pressed, which undoes that. Its reply held, the editor is still on the
;; block, and what's typed there is saved there, a step of its own, which
;; Ctrl+Z undoes: the same steps, the text in the block it's typed in (as
;; before). What's typed after Ctrl+Z is typed in the editor the undo
;; opens, and saved, as with the save quick (there, the block above): not
;; saved by ArrowUp before the undo, which would undo it instead

(defn- up-type-then!
  [held? n]
  (let [[a b :as ids] (history!)]
    (edit-at-end! b "beta one two")
    (util/press-seq " three" {:delay 10})
    (mark! (when held? :saves))
    (k/press "ArrowUp")
    (if held?
      (held! b "beta one two three")
      (settled!))
    (type! "fresh")
    (presses! undo n)
    (when held?
      (release!))
    (settled!)
    (let [undone {"alpha" (db-title a) "beta" (db-title b)}]
      (presses! redo 1)
      (settled!)
      {:undone undone :redone {"alpha" (db-title a) "beta" (db-title b)} :ids ids})))

(deftest arrow-up-then-typing-then-an-undo-while-the-save-reply-is-held-undoes-the-typing
  (testing "ArrowUp, typing, Ctrl+Z, before the save's reply; then Ctrl+Shift+Z"
    (let [control (up-type-then! false 1)
          _ (fixtures/create-page)
          held (up-type-then! true 1)]
      (is (= {"alpha" "alpha" "beta" "beta one two three"} (:undone control))
          "the control: the undo undoes the text typed in the block above, the block's save kept")
      (is (= (:undone control) (:undone held)) "the same steps undone")
      (is (= {"alpha" "alphafresh" "beta" "beta one two three"} (:redone control)) "the control: the redo redoes it")
      (is (= {"alpha" "alpha" "beta" "beta one two threefresh"} (:redone held))
          "the reply held: the redo redoes it, in the block it was typed in"))))


(defn- up-undo-type!
  "From the history (`history!`), edits beta, types \" three\", presses
  ArrowUp, types \"fresh\", presses Ctrl+Z, types \" kept\". With `held?`,
  the reply to ArrowUp's save held until then. Returns the blocks' saved
  texts, the block the editor is on and its text, once all is in and
  saved, then after Ctrl+Z, then after another."
  [held?]
  (let [[a b] (history!)
        named #(get {a "alpha" b "beta"} % %)
        seen #(let [{:strs [editor value]} (ui-state)]
                {"alpha" (db-title a) "beta" (db-title b) "editor" (named editor) "value" value})]
    (edit-at-end! b "beta one two")
    (util/press-seq " three" {:delay 10})
    (mark! (when held? :saves))
    (k/press "ArrowUp")
    (if held?
      (held! b "beta one two three")
      (settled!))
    (type! "fresh")
    (presses! undo 1)
    ;; the save quick, the undo is done before what's typed next
    (when-not held?
      (settled!))
    (type! " kept")
    (when held?
      (frames! 10)
      (is (= {"alpha" "alpha" "beta" "beta one two threefresh" "editor" "beta" "value" "beta one two threefresh kept"}
             (seen))
          "while the save's reply is held, the editor is still on beta, all the text typed in it; Ctrl+Z saved the text typed before it, as an undo does")
      (release!))
    (settled!)
    (saved!)
    (into [(seen)]
          (for [_ (range 2)]
            (do (presses! undo 1)
                (settled!)
                (saved!)
                (select-keys (seen) ["alpha" "beta" "editor"]))))))

(deftest arrow-up-then-typing-then-an-undo-then-typing-while-the-save-reply-is-held-keeps-the-text-typed-after-it
  (testing "ArrowUp, typing, Ctrl+Z, typing, before the save's reply; then Ctrl+Z twice"
    (let [control (up-undo-type! false)
          _ (fixtures/create-page)
          held (up-undo-type! true)]
      (is (= [{"alpha" "alpha kept" "beta" "beta one two three" "editor" "alpha" "value" "alpha kept"}
              {"alpha" "alpha" "beta" "beta one two three" "editor" "alpha"}
              {"alpha" "alpha" "beta" "beta one two" "editor" "beta"}]
             control)
          "the control: the undo undoes the text typed in the block above, what's typed after it is typed there, and saved; the undos after undo that, then the block's save")
      (is (= [{"alpha" "alpha" "beta" "beta one two three kept" "editor" "beta" "value" "beta one two three kept"}
              {"alpha" "alpha" "beta" "beta one two three" "editor" "beta"}
              {"alpha" "alpha" "beta" "beta one two" "editor" "beta"}]
             held)
          (format "the reply held: the same, in the block it's typed in (%s)" (pr-str held))))))

;; ---------------------------------------------------------------------------
;; The save failing, the db worker throwing on it. With the save quick, Esc
;; leaves the editor open, its text as typed, the failure logged as a failed
;; save's (`:worker-request-failed`); Ctrl+Z then saves the editor's text
;; first, which fails too, and isn't done. So, the save's reply held, the
;; undo waits for it, and, the save failed, isn't done, nor is any other
;; key pressed meanwhile: the editor keeps its text as typed, what's typed
;; after the keys too, and the history is as it was. Once the worker saves
;; again, Esc saves that text, and Ctrl+Z and Ctrl+Shift+Z do what they do

(defn- fault!
  "With `on`, the db worker throws on the app's requests to apply outliner
  ops from now on: on all of them (true), or on those that include `on`
  (a string); with nil, on none."
  [on]
  (util/page-value (if on "the worker's saves throw" "the worker saves again")
                   "(on) => { window.__e2eReplies.fault = on || null; }" on))

(defn- fault-state
  []
  (util/page-value "the saves rewritten, and the worker's throws"
                   "() => { const s = window.__e2eReplies;
                            return { faulted: s.faulted, thrown: s.thrown, error: s.error }; }"
                   nil))

(defn- watch-page!
  "Notes, from now on, the app's console messages saying a request to the
  db worker failed (its save-failure log, `:worker-request-failed`), and
  the errors left uncaught in the page. Returns a fn that stops noting and
  returns them: {:failed-logs [...] :uncaught [...]}. (As in
  `worker-call-reject-basic-test`.)"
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

(defn- failure-checked!
  "Checks what the page logged, `logs` (`watch-page!`), and the saves the
  worker threw on, `fault` (`fault-state`), for `what`: the failed saves
  are logged as other failed saves are, the worker's error with the
  thread-api's name, and nothing's thrown uncaught."
  [what {:keys [failed-logs uncaught]} fault]
  (println (format "E2E-NOTE: %s: saves %s; %d :worker-request-failed log(s)"
                   what (pr-str fault) (count failed-logs)))
  (is (nil? (get fault "error")) (str what ": the init script rewrote the saves"))
  (is (and (pos? (get fault "faulted")) (= (get fault "faulted") (get fault "thrown")))
      (str what ": the worker threw on each save rewritten"))
  (is (seq failed-logs)
      (str what ": the failed save is logged as other failed saves are (:worker-request-failed)"))
  (is (every? #(and (string/includes? % (pr-str fault-message))
                    (string/includes? % ":thread-api :thread-api/apply-outliner-ops"))
              failed-logs)
      (str what ": the error logged is the worker's, with the thread-api's name: " (pr-str (first failed-logs))))
  (is (empty? uncaught) (str what ": nothing is thrown uncaught in the page: " (pr-str uncaught))))

(defn- failed-then!
  "From the history (`history!`), with `undone?` once Ctrl+Z has undone
  beta's last step, edits beta, types \" UNSAVED\" at its end, the db
  worker throwing on the saves, and presses Esc, whose save fails; then
  does `steps` (as `esc-then!`'s). With `held?`, the reply to Esc's save,
  the worker's throw, held until then: the editor still open, all the text
  typed in it, nothing undone. Then, the worker saving again, does `then`,
  each :esc, or `[key n]`. Returns what's observed once all is in (the
  editor's own save of what's typed, 450 ms after the last key, failed as
  well), then after each of `then`; what the page logged, and the saves
  the worker threw on."
  [held? steps then & {:keys [undone?]}]
  (let [[_a b :as ids] (history!)
        saved (if undone? "beta one" "beta one two")
        typed (str saved " UNSAVED")]
    (if undone?
      ;; the undo opens the editor on beta
      (do (presses! undo 1)
          (settled!)
          (util/wait-for-page-fn! "the undo done, the editor on beta, its text undone"
                                  "([id, value]) => { const e = document.querySelector('.editor-wrapper textarea');
                                                      return !!e && e.id === 'edit-block-' + id && e.value === value; }"
                                  [b saved])
          (util/move-cursor-to-end))
      (edit-at-end! b saved))
    (let [stop-watching! (watch-page!)]
      (fault! true)
      (util/press-seq " UNSAVED" {:delay 10})
      (mark! (when held? :saves))
      (k/esc)
      (if held?
        (held! b typed)
        (settled!))
      (doseq [step steps]
        (if (string? step)
          (type! step)
          (let [[key n] step] (presses! key n)))
        (when-not (or held? (string? step))
          (settled!)))
      (when held?
        (frames! 10)
        (is (= saved (db-title b)) "while the save's reply is held, nothing is undone")
        (is (= {"editor" b "value" (apply str typed (filter string? steps))}
               (select-keys (ui-state) ["editor" "value"]))
            "while the save's reply is held, the editor is still open, all the text typed in it")
        (release!))
      (settled!)
      ;; longer than the editor waits to save on its own
      (frames! 40)
      (settled!)
      (let [failed (observed ids)
            fault (fault-state)
            _ (fault! nil)
            seen (into [failed]
                       (for [step then]
                         (do (if (= :esc step)
                               (k/esc)
                               (let [[key n] step] (presses! key n)))
                             (settled!)
                             (observed ids))))]
        {:seen seen :logs (stop-watching!) :fault fault}))))

(defn- failed-as-with-the-save-quick!
  "Runs `failed-then!` with the save quick, the control, then with its
  reply held; checks both see the same, that the control saw `want` (each
  of what's observed, in turn, the keys of `want`'s), and each failure."
  [steps then want]
  (let [control (failed-then! false steps then)
        _ (fixtures/create-page)
        held (failed-then! true steps then)]
    (failure-checked! "the save quick" (:logs control) (:fault control))
    (failure-checked! "the save's reply held" (:logs held) (:fault held))
    (is (= want (mapv #(select-keys %1 (keys %2)) (:seen control) want))
        (format "the control, the save quick (%s)" (pr-str (:seen control))))
    (is (= (count want) (count (:seen control))) "the control: as much observed as wanted")
    (is (= (:seen control) (:seen held))
        (format "the save's reply held, the same keys do what they do with the save quick (%s)"
                (pr-str (:seen held))))))

(def ^:private recovered
  "Once the worker saves again: Esc saves the text, Ctrl+Z twice undoes
  that, then the step before, Ctrl+Shift+Z twice redoes them."
  [:esc [undo 1] [undo 1] [redo 1] [redo 1]])

(def ^:private recovered-want
  [{"title" "beta one two UNSAVED" "editor" nil "selected" ["beta"]}
   {"title" "beta one two" "editor" "beta" "value" "beta one two"}
   {"title" "beta one" "editor" "beta" "value" "beta one"}
   {"title" "beta one two" "editor" "beta" "value" "beta one two"}
   {"title" "beta one two UNSAVED" "editor" "beta" "value" "beta one two UNSAVED"}])

(deftest esc-its-save-failing-then-an-undo-while-the-reply-is-held-keeps-the-text-and-undoes-nothing
  (testing "Esc, its save failing, Ctrl+Z, before the save's reply; then, the worker saving again, Esc, Ctrl+Z twice, Ctrl+Shift+Z twice"
    (failed-as-with-the-save-quick!
     [[undo 1]] recovered
     (into [{"title" "beta one two" "editor" "beta" "value" "beta one two UNSAVED" "selected" []}]
           recovered-want))))

(deftest esc-its-save-failing-then-two-undos-while-the-reply-is-held-keep-the-text-and-undo-nothing
  (testing "Esc, its save failing, Ctrl+Z twice, before the save's reply; then, the worker saving again, Esc, Ctrl+Z twice, Ctrl+Shift+Z twice"
    (failed-as-with-the-save-quick!
     [[undo 2]] recovered
     (into [{"title" "beta one two" "editor" "beta" "value" "beta one two UNSAVED" "selected" []}]
           recovered-want))))

(deftest esc-its-save-failing-then-an-undo-then-typing-while-the-reply-is-held-keeps-all-the-text
  (testing "Esc, its save failing, Ctrl+Z, typing, before the save's reply; then, the worker saving again, Esc, Ctrl+Z, Ctrl+Shift+Z"
    (failed-as-with-the-save-quick!
     [[undo 1] " kept"] [:esc [undo 1] [redo 1]]
     [{"title" "beta one two" "editor" "beta" "value" "beta one two UNSAVED kept" "selected" []}
      {"title" "beta one two UNSAVED kept" "editor" nil "selected" ["beta"]}
      {"title" "beta one two" "editor" "beta" "value" "beta one two"}
      {"title" "beta one two UNSAVED kept" "editor" "beta" "value" "beta one two UNSAVED kept"}])))

(deftest esc-its-save-failing-then-an-undo-and-a-redo-while-the-reply-is-held-do-neither
  ;; a redo, pressed meanwhile after the undo, the one the failed save
  ;; waited for, isn't done either: there's one to redo (beta's last step,
  ;; undone before the editing), which would replace the editor's text,
  ;; never saved. With the save quick, the redo, saving nothing first, is
  ;; done: the text typed before Esc is gone (as before, a redo with text
  ;; in the editor that's not saved)
  (testing "Ctrl+Z; then Esc, its save failing, Ctrl+Z, Ctrl+Shift+Z, before the save's reply; then, the worker saving again, Esc, Ctrl+Z, Ctrl+Shift+Z"
    (let [control (failed-then! false [[undo 1] [redo 1]] [] :undone? true)
          _ (fixtures/create-page)
          held (failed-then! true [[undo 1] [redo 1]] [:esc [undo 1] [redo 1]] :undone? true)]
      (println (format "E2E-NOTE: the save quick, the redo after the failed save: %s" (pr-str (:seen control))))
      (failure-checked! "the save's reply held" (:logs held) (:fault held))
      (is (= [{"title" "beta one" "editor" "beta" "value" "beta one UNSAVED" "selected" []}
              {"title" "beta one UNSAVED" "editor" nil "value" nil "selected" ["beta"]}
              {"title" "beta one" "editor" "beta" "value" "beta one" "selected" []}
              {"title" "beta one UNSAVED" "editor" "beta" "value" "beta one UNSAVED" "selected" []}]
             (mapv #(select-keys % ["title" "editor" "value" "selected"]) (:seen held)))
          (format "the save failed: neither the undo nor the redo is done, the text kept as typed; once the worker saves again, Esc saves it, Ctrl+Z and Ctrl+Shift+Z undo and redo it (%s)"
                  (pr-str (:seen held)))))))

;; ArrowUp, which keeps an editor: Ctrl+Z, pressed while its save waits,
;; saves the text typed before it, a save of its own; that one failing,
;; the editor doesn't move to the block above, nor is the undo done: the
;; text typed before and after Ctrl+Z is kept in the editor, as typed.
;; With the save quick, the editor is in the block above by then, and the
;; text typed there is kept there, the undo's save of it failing as well

(defn- up-failed-then!
  "From the history (`history!`), edits beta, types \" three\", presses
  ArrowUp, types \"fresh\", presses Ctrl+Z, types \" kept\", the db worker
  throwing on the saves of text with \"fresh\". With `held?`, the reply to
  ArrowUp's save held until then. Then, the worker saving again, presses
  Esc, then Ctrl+Z twice. Returns the blocks' saved texts, the block the
  editor is on and its text, once all is in, then after each of those."
  [held?]
  (let [[a b] (history!)
        named #(get {a "alpha" b "beta"} % %)
        seen #(let [{:strs [editor value]} (ui-state)]
                {"alpha" (db-title a) "beta" (db-title b) "editor" (named editor) "value" value})
        stop-watching! (watch-page!)]
    (edit-at-end! b "beta one two")
    (util/press-seq " three" {:delay 10})
    (fault! "fresh")
    (mark! (when held? :saves))
    (k/press "ArrowUp")
    (if held?
      (held! b "beta one two three")
      (settled!))
    (type! "fresh")
    (presses! undo 1)
    (when-not held?
      (settled!))
    (type! " kept")
    (when held?
      (frames! 10)
      (is (= {"alpha" "alpha" "beta" "beta one two three" "editor" "beta" "value" "beta one two threefresh kept"}
             (seen))
          "while the save's reply is held (its transaction in the db), the editor is still on beta, all the text typed in it")
      (release!))
    (settled!)
    (frames! 40)
    (settled!)
    (let [failed (seen)
          fault (fault-state)]
      (fault! nil)
      {:seen (into [failed]
                   (for [step [:esc [undo 1] [undo 1]]]
                     (do (if (= :esc step)
                           (k/esc)
                           (let [[key n] step] (presses! key n)))
                         (settled!)
                         (select-keys (seen) ["alpha" "beta" "editor"]))))
       :logs (stop-watching!)
       :fault fault})))

(deftest arrow-up-then-typing-then-an-undo-its-save-failing-while-the-reply-is-held-keeps-the-text
  (testing "ArrowUp, typing, Ctrl+Z, its save failing, typing, before ArrowUp's save's reply; then, the worker saving again, Esc, Ctrl+Z twice"
    (let [control (up-failed-then! false)
          _ (fixtures/create-page)
          held (up-failed-then! true)]
      (failure-checked! "the save quick" (:logs control) (:fault control))
      (failure-checked! "the save's reply held" (:logs held) (:fault held))
      (is (= [{"alpha" "alpha" "beta" "beta one two three" "editor" "alpha" "value" "alphafresh kept"}
              {"alpha" "alphafresh kept" "beta" "beta one two three" "editor" nil}
              {"alpha" "alpha" "beta" "beta one two three" "editor" "alpha"}
              {"alpha" "alpha" "beta" "beta one two" "editor" "beta"}]
             (:seen control))
          (format "the control: the editor moved, the text typed in the block above is kept there, the undo not done; once the worker saves again, Esc saves it, Ctrl+Z undoes it, then beta's save (%s)"
                  (pr-str (:seen control))))
      (is (= [{"alpha" "alpha" "beta" "beta one two three" "editor" "beta" "value" "beta one two threefresh kept"}
              {"alpha" "alpha" "beta" "beta one two threefresh kept" "editor" nil}
              {"alpha" "alpha" "beta" "beta one two three" "editor" "beta"}
              {"alpha" "alpha" "beta" "beta one two" "editor" "beta"}]
             (:seen held))
          (format "the reply held: the same, the text kept in the block it's typed in, the editor not moved (%s)"
                  (pr-str (:seen held)))))))

(deftest esc-its-save-failing-then-an-undo-then-typing-the-worker-saving-again-saves-the-text-as-typed
  ;; the failure passing: the worker saves again before the failed save's
  ;; reply is in. The undo that waited on it isn't done; what's in the
  ;; editor, the text typed after Ctrl+Z too, is saved as typed text is, a
  ;; step of its own
  (testing "Esc, its save failing, Ctrl+Z, typing, the worker saving again, then the save's reply; then Ctrl+Z, Ctrl+Shift+Z"
    (let [[_a b :as ids] (history!)
          stop-watching! (watch-page!)]
      (edit-at-end! b "beta one two")
      (fault! true)
      (util/press-seq " UNSAVED" {:delay 10})
      (mark! :saves)
      (k/esc)
      (held! b "beta one two UNSAVED")
      (presses! undo 1)
      (type! " kept")
      (frames! 10)
      (is (= "beta one two" (db-title b)) "while the save's reply is held, nothing is undone")
      (fault! nil)
      (release!)
      (settled!)
      (saved!)
      (let [fault (fault-state)
            seen (into [(observed ids)]
                       (for [[key n] [[undo 1] [redo 1]]]
                         (do (presses! key n)
                             (settled!)
                             (observed ids))))]
        (failure-checked! "the save's reply held" (stop-watching!) fault)
        (is (= [{"title" "beta one two UNSAVED kept" "editor" "beta" "value" "beta one two UNSAVED kept"}
                {"title" "beta one two" "editor" "beta" "value" "beta one two"}
                {"title" "beta one two UNSAVED kept" "editor" "beta" "value" "beta one two UNSAVED kept"}]
               (mapv #(select-keys % ["title" "editor" "value"]) seen))
            (format "the undo not done, the editor's text is saved as typed, a step Ctrl+Z undoes and Ctrl+Shift+Z redoes (%s)"
                    (pr-str seen)))))))

(defn- up-undo-then-type!
  "From the history (`history!`), edits beta, types \" three\", presses
  ArrowUp, then Ctrl+Z, nothing typed between, then types \" kept\".
  With `held?`, the reply to ArrowUp's save held until then; with
  :requests, its request itself, the UI's db without its transaction
  yet: Ctrl+Z's save of the editor's text is then ArrowUp's, the one on
  its way. Returns the blocks' saved texts, the block the editor is on and
  its text, once all is in and saved, then after Ctrl+Z, then after
  another."
  [held?]
  (let [[a b] (history!)
        named #(get {a "alpha" b "beta"} % %)
        seen #(let [{:strs [editor value]} (ui-state)]
                {"alpha" (db-title a) "beta" (db-title b) "editor" (named editor) "value" value})]
    (edit-at-end! b "beta one two")
    (util/press-seq " three" {:delay 10})
    (mark! (cond (= :requests held?) :requests held? :saves))
    (k/press "ArrowUp")
    (if held?
      (held! b "beta one two three")
      (settled!))
    (presses! undo 1)
    (when-not held?
      (settled!))
    (type! " kept")
    (when held?
      (frames! 10)
      (release!))
    (settled!)
    (saved!)
    (into [(seen)]
          (for [_ (range 2)]
            (do (presses! undo 1)
                (settled!)
                (saved!)
                (select-keys (seen) ["alpha" "beta" "editor"]))))))

(deftest arrow-up-then-an-undo-then-typing-while-the-save-reply-is-held-keeps-the-text-typed-after-it
  ;; the save's request held, the UI's db without its transaction yet:
  ;; Ctrl+Z's save of the editor's text is ArrowUp's own, on its way, and
  ;; the move, run once that's in, waits on nothing more (not on that save,
  ;; which waits on the move)
  (testing "ArrowUp, Ctrl+Z, typing, before the save's reply, or before its request reaches the worker; then Ctrl+Z twice"
    (let [control (up-undo-then-type! false)
          _ (fixtures/create-page)
          held (up-undo-then-type! true)
          _ (fixtures/create-page)
          requests-held (up-undo-then-type! :requests)]
      (is (= [{"alpha" "alpha" "beta" "beta one two kept" "editor" "beta" "value" "beta one two kept"}
              {"alpha" "alpha" "beta" "beta one two" "editor" "beta"}
              {"alpha" "alpha" "beta" "beta one" "editor" "beta"}]
             control)
          (format "the control: the undo undoes the block's save, what's typed after it is typed in the editor it opens, and saved (%s)"
                  (pr-str control)))
      (is (= control held)
          (format "the reply held: the same (%s)" (pr-str held)))
      (is (= control requests-held)
          (format "the request held: the same (%s)" (pr-str requests-held))))))
