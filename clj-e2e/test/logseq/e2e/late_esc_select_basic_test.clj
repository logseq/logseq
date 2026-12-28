(ns logseq.e2e.late-esc-select-basic-test
  "Esc in the editor saves the block and, once that save has landed,
  selects it. Should the user move on meanwhile (edit another block,
  select or unselect blocks, go to another page, open a dialog or the
  search, even if all is as it was again), that
  select, late, is left out: it would take them from where they went, and
  close the editor of a block they're typing in, losing what's typed. The
  editor, still in the block's edit, leaves it then, as Esc asks, text
  typed in it meanwhile saved first; another block's edit, or a new edit
  of the block, is left alone. The block's text is saved all the same.
  With nothing done meanwhile, an arrow key (or a few) pressed before the
  Esc that moves on to the block below once the save lands, or the search
  Cmd+K opens (an Esc too), it selects as it always has.
  These tests hold the db worker's replies to outliner ops, as a busy
  worker would be late with them, press Esc, do something else, then let
  the replies through: before the editor would save text typed meanwhile
  on its own (450 ms after the last key)."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.playwright-page :as pw-page]
            [logseq.e2e.util :as util]
            [wally.main :as w]))

(def ^:private hold-replies-js
  "Init script: counts the app's requests to the db worker to apply outliner
  ops, and their replies. It holds those replies, in order, while
  `window.__e2eReplies.hold` is true, until `release()`, or, the first op
  held's, `releaseFirst()`, as a busy worker answers one op after the
  other. Every other message
  goes through. It also notes every message to and from a worker by
  animation frame (`frame`, `busy`), and every request still waiting for
  its reply (`pending`), for `wait-for-quiet!`. (As in
  `leave-edit-save-reply-basic-test`.)"
  "(() => {
     const s = window.__e2eReplies = { hold: false, sent: 0, delivered: 0, held: [],
                                       frame: 0, busy: 0, seq: 0, mark: 0, pending: new Map() };
     const tick = () => {
       s.frame++;
       for (const n of s.pending.values()) if (n > s.mark) { s.busy = s.frame; break; }
       requestAnimationFrame(tick);
     };
     requestAnimationFrame(tick);
     const ids = new Set();
     const post = Worker.prototype.postMessage;
     Worker.prototype.postMessage = function (m, ...rest) {
       try {
         if (m && m.id) s.pending.set(m.id, ++s.seq);
         if (m && m.type === 'APPLY'
             && JSON.stringify(m.argumentList || []).includes('thread-api/apply-outliner-ops')) {
           ids.add(m.id);
           s.sent++;
         }
       } catch (e) {}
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
         const deliver = () => { if (ids.delete(id)) s.delivered++; call(); };
         if (s.hold) s.held.push({ id, deliver }); else deliver();
       }, opts);
     };
     s.release = () => { s.hold = false; s.mark = s.seq; for (const h of s.held.splice(0)) h.deliver(); };
     s.releaseFirst = () => {
       const first = s.held.length && s.held[0].id;
       const now = s.held.filter(h => h.id === first);
       s.held = s.held.filter(h => h.id !== first);
       for (const h of now) h.deliver();
     };
   })();")

(defn- with-held-replies
  [f]
  (.addInitScript (w/get-page) hold-replies-js)
  (pw-page/reload-and-wait-app-ready! "late-esc-select: worker replies that can be held")
  (assert/assert-graph-loaded?)
  (f))

(defn- release-held-replies
  "However the test ends, what's held goes through, and no dialog is left
  open: the next test's page, and the graph's validation, need them so."
  [f]
  (try
    (f)
    (finally
      (util/page-value "release what's held" "() => window.__e2eReplies.release()" nil)
      ;; Esc empties the search's input first, then closes it
      (loop [n 0]
        (when (and (< n 5)
                   (util/page-value "a dialog open" "() => !!document.querySelector('[role=dialog]')" nil))
          (k/esc)
          (when-not (util/wait-for-page-fn "no dialog open" "() => !document.querySelector('[role=dialog]')" nil
                                           :timeout-ms 2000)
            (recur (inc n))))))))

(use-fixtures :once fixtures/open-page with-held-replies)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph
  release-held-replies)

(def ^:private state-js
  "The block the editor is on, its text, the ids of the selected blocks in
  the order they show, whether the search (Cmd+K) is open, and the
  location's hash."
  "() => {
     const e = document.querySelector('.editor-wrapper textarea');
     const selected = [...document.querySelectorAll('.ls-block.selected[blockid]')]
       .filter(b => !b.parentElement.closest('.ls-block.selected'))
       .map(b => b.getAttribute('blockid'));
     return { editor: e && e.id.startsWith('edit-block-') ? e.id.slice('edit-block-'.length) : null,
              value: e ? e.value : null,
              selected: [...new Set(selected)],
              search: !!document.querySelector('.ls-dialog-cmdk'),
              hash: window.location.hash };
   }")

(defn- ui-state
  []
  (util/page-value "the editor, the selected blocks and the search" state-js nil))

(defn- ui-is?
  "Waits until the keys of `want` in `state-js`'s are `want`. Returns
  whether they are."
  [what want & {:keys [timeout-ms] :or {timeout-ms 10000}}]
  (util/wait-for-page-fn what
                         (str "(want) => { const s = (" state-js ")();
                                           return Object.keys(want).every((k) => JSON.stringify(s[k]) === JSON.stringify(want[k])); }")
                         want
                         :timeout-ms timeout-ms))

(def ^:private page-block-ids-js
  "The ids of the page's blocks, in the order they show."
  "() => [...document.querySelectorAll('.ls-page-blocks .page-blocks-inner .ls-block[blockid]')].map(b => b.getAttribute('blockid'))")

(defn- replies
  []
  (util/page-value "outliner ops sent and answered"
                   "() => { const s = window.__e2eReplies;
                            return { sent: s.sent, delivered: s.delivered, held: s.held.length }; }"
                   nil))

(defn- mark!
  "Marks what's sent from here on for `wait-for-quiet!`, and holds the db
  worker's replies to outliner ops from here on with `hold?`."
  [hold?]
  (util/page-value "mark what's sent from here on, and hold the db worker's replies if asked"
                   "(hold) => { const s = window.__e2eReplies; s.mark = s.seq; if (hold) s.hold = true; }"
                   (boolean hold?)))

(defn- release!
  []
  (util/page-value "release the held replies"
                   "() => { setTimeout(() => window.__e2eReplies.release(), 0); }" nil))

(defn- wait-for-quiet!
  []
  (util/wait-for-page-fn! "the app quiet: every outliner op answered, no request to a worker on its way, three frames since the last message"
                          "() => { const s = window.__e2eReplies;
                                   if (s.hold || s.held.length > 0 || s.delivered !== s.sent) return false;
                                   for (const n of s.pending.values()) if (n > s.mark) return false;
                                   return s.frame - s.busy >= 3; }"
                          nil))

(defn- frames!
  [n]
  (let [target (+ n (get (util/page-value "the animation frame now" "() => ({ frame: window.__e2eReplies.frame })" nil)
                         "frame"))]
    (util/wait-for-page-fn! (format "%d animation frames" n)
                            "(target) => window.__e2eReplies.frame >= target"
                            target)))

(defn- api-value
  "The value `js`, a function of `arg` returning a promise, resolves to, as
  JSON data."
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
  [id]
  (get (api-value "the block" "(id) => window.logseq.api.get_block(id)" id) "title"))

(defn- blocks!
  "The page's blocks with `titles`, saved, and no editor. Returns their ids,
  in the order they show."
  [titles]
  (b/new-blocks titles)
  (mark! false)
  (util/exit-edit)
  (wait-for-quiet!)
  (let [ids (util/page-value "the page's blocks" page-block-ids-js nil)]
    (is (= (count titles) (count ids)) "the page's blocks")
    ids))

(defn- block-content
  [id]
  (format ".ls-block[blockid=\"%s\"] .block-content" id))

(defn- edit-at-end!
  "Edits block `id`, its saved text `saved`, the caret at its end."
  [id saved]
  (w/click (block-content id))
  (util/wait-for-page-fn! "the block edited, its saved text in the editor"
                          "([id, value]) => { const e = document.querySelector('.editor-wrapper textarea');
                                              return !!e && e.id === 'edit-block-' + id && e.value === value; }"
                          [id saved])
  (util/move-cursor-to-end))

(defn- typed-then-held!
  "Edits block `id`, its saved text `saved`, types `typed` at its end, the
  db worker's replies to outliner ops held from before the typing, then
  presses `keys` (Esc), which save the block and wait for that save to
  leave. Checks that the save was sent, its reply not in yet, and
  the editor still on the block."
  [id saved typed & keys]
  (edit-at-end! id saved)
  (let [{:strs [sent]} (replies)]
    (mark! true)
    (util/press-seq typed {:delay 10})
    (doseq [key keys] (k/press key {:delay 10}))
    (frames! 3)
    (let [{:strs [delivered] sent' "sent"} (replies)]
      (is (> sent' sent) "the block's save was sent to the db worker")
      (is (< delivered sent') "the worker's reply to the save isn't delivered yet"))
    (is (= id (get (ui-state) "editor"))
        "while the save's reply is held, the editor is still on the block")))

(defn- release-and-settle!
  []
  (release!)
  (wait-for-quiet!)
  (frames! 10)
  (wait-for-quiet!))

;; ---------------------------------------------------------------------------
;; Moved on: the late select is left out

(deftest esc-then-a-click-into-another-block-and-typing-keeps-that-block-in-edit
  ;; that edit isn't Esc's to leave
  (testing "Esc in block B, its save's reply held; a click into block A and typing there; then the reply"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "Escape")
      (w/click (block-content a))
      (is (ui-is? (format "the editor on block %s" a) {"editor" a "value" "alpha"})
          (format "the click edits block A (%s)" (pr-str (ui-state))))
      (util/move-cursor-to-end)
      (util/press-seq "fresh" {:delay 10})
      (release-and-settle!)
      (is (= {"editor" a "value" "alphafresh" "selected" []} (select-keys (ui-state) ["editor" "value" "selected"]))
          "the reply in, block A is still in edit, all its text in it, nothing selected")
      (is (= "beta edited" (db-title b)) "block B's text is saved")
      (util/exit-edit)
      (wait-for-quiet!)
      (is (= "alphafresh" (db-title a)) "block A's text typed meanwhile is saved"))))

(defn- ctrl-click!
  "Ctrl/Cmd+click on block `id`: selects it, or unselects it if selected."
  [id]
  (.click (w/-query (block-content id))
          (doto (com.microsoft.playwright.Locator$ClickOptions.)
            (.setModifiers [com.microsoft.playwright.options.KeyboardModifier/CONTROLORMETA]))))

(deftest esc-then-blocks-selected-keeps-that-selection
  ;; the click selecting leaves block B in its edit; Esc leaves it
  (testing "Esc in block B, its save's reply held; block A selected (Ctrl/Cmd+click); then the reply"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "Escape")
      (ctrl-click! a)
      (is (ui-is? (format "block %s selected" a) {"selected" [a]})
          (format "the Ctrl/Cmd+click selects block A (%s)" (pr-str (ui-state))))
      (release-and-settle!)
      (is (ui-is? (format "no editor, block %s still selected" a) {"editor" nil "selected" [a]})
          (format "the reply in, block A's selection is as the user left it, block B's edit left (%s)" (pr-str (ui-state))))
      (is (= "beta edited" (db-title b)) "block B's text is saved"))))

(deftest esc-then-a-block-selected-and-unselected-leaves-the-editor-selecting-nothing
  ;; nothing selected again, as at the Esc: the user went on all the same
  (testing "Esc in block B, its save's reply held; block A selected, then unselected (Ctrl/Cmd+click twice); then the reply"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "Escape")
      (ctrl-click! a)
      (is (ui-is? (format "block %s selected" a) {"selected" [a]})
          (format "the first Ctrl/Cmd+click selects block A (%s)" (pr-str (ui-state))))
      (ctrl-click! a)
      (is (ui-is? "nothing selected" {"selected" []})
          (format "the second unselects it (%s)" (pr-str (ui-state))))
      (release-and-settle!)
      (is (ui-is? "no editor, nothing selected" {"editor" nil "selected" []})
          (format "the reply in, block B isn't selected: the editor leaves its edit, as Esc asks, selecting nothing (%s)" (pr-str (ui-state))))
      (is (= "beta edited" (db-title b)) "block B's text is saved"))))

(defn- to-another-page-and-back!
  "To another page, where block `b` isn't, then back to the page left, the
  block in its edit again."
  [b]
  (let [hash (get (ui-state) "hash")]
    (util/page-value "to another page, all pages" "() => { window.location.hash = '#/all-pages'; }" nil)
    (util/wait-for-page-fn! "another page, the block not on it"
                            "(b) => window.location.hash.startsWith('#/all-pages') && !document.querySelector(`.ls-block[blockid='${b}']`)"
                            b)
    (util/page-value "back to the page left" "(hash) => { window.location.hash = hash; }" hash)
    (util/wait-for-page-fn! "the page left shown again, the block in its editor"
                            "([hash, b]) => window.location.hash === hash && !!document.getElementById('edit-block-' + b)"
                            [hash b])))

(deftest esc-then-another-page-and-back-leaves-the-editor-selecting-nothing
  (testing "Esc in block B, its save's reply held; another page, then back; then the reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "Escape")
      (to-another-page-and-back! b)
      (frames! 10)
      (is (= b (get (ui-state) "editor")) "back on the page, block B is still in its edit")
      (release-and-settle!)
      (is (ui-is? "no editor, nothing selected" {"editor" nil "selected" []})
          (format "the reply in, the editor leaves block B's edit, as Esc asks, selecting nothing (%s)" (pr-str (ui-state))))
      (is (= "beta edited" (db-title b)) "block B's text is saved"))))

(deftest esc-then-another-page-and-back-then-typing-saves-it-all-and-leaves
  (testing "Esc in block B, its save's reply held; another page, then back; typing more in B; then the reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "Escape")
      (to-another-page-and-back! b)
      (frames! 10)
      (w/click (str "#edit-block-" b))
      (util/move-cursor-to-end)
      (util/press-seq " more" {:delay 10})
      (is (= {"editor" b "value" "beta edited more"} (select-keys (ui-state) ["editor" "value"]))
          "the text typed is in block B's editor")
      (release-and-settle!)
      (is (ui-is? "no editor, nothing selected" {"editor" nil "selected" []})
          (format "the reply in, the editor leaves block B's edit, selecting nothing (%s)" (pr-str (ui-state))))
      (is (= "beta edited more" (db-title b)) "block B's text, all of it, is saved"))))

(deftest esc-then-the-block-edited-anew-keeps-that-edit
  ;; another edit of the block, not Esc's to leave
  (testing "Esc in block B, its save's reply held; a click into block A, then into B again, and typing there; then the reply"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "Escape")
      (w/click (block-content a))
      (is (ui-is? (format "the editor on block %s" a) {"editor" a "value" "alpha"})
          (format "the click edits block A (%s)" (pr-str (ui-state))))
      (w/click (block-content b))
      (is (ui-is? (format "the editor on block %s" b) {"editor" b "value" "beta edited"})
          (format "the click edits block B anew (%s)" (pr-str (ui-state))))
      (util/move-cursor-to-end)
      (util/press-seq " again" {:delay 10})
      (release-and-settle!)
      (is (= {"editor" b "value" "beta edited again" "selected" []} (select-keys (ui-state) ["editor" "value" "selected"]))
          "the reply in, block B is still in its new edit, all its text in it, nothing selected")
      (util/exit-edit)
      (wait-for-quiet!)
      (is (= "beta edited again" (db-title b)) "block B's text typed meanwhile is saved"))))

(deftest esc-then-another-block-edited-and-back-keeps-the-block-s-new-edit
  ;; the editor on block B again, as at the Esc, nothing typed: but in an
  ;; edit of its own, not Esc's to leave
  (testing "Esc in block B, its save's reply held; a click into block A, then back into B, nothing typed; then the reply"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "Escape")
      (w/click (block-content a))
      (is (ui-is? (format "the editor on block %s" a) {"editor" a "value" "alpha"})
          (format "the click edits block A (%s)" (pr-str (ui-state))))
      (w/click (block-content b))
      (is (ui-is? (format "the editor on block %s" b) {"editor" b "value" "beta edited"})
          (format "the click edits block B anew (%s)" (pr-str (ui-state))))
      (release-and-settle!)
      (is (= {"editor" b "value" "beta edited" "selected" []} (select-keys (ui-state) ["editor" "value" "selected"]))
          "the reply in, block B is still in its new edit, its text in it, nothing selected")
      (is (= "beta edited" (db-title b)) "block B's text is saved"))))

(def ^:private search-input-js
  "The search's input: its text, and whether it has the focus."
  "() => { const i = document.querySelector('.ls-dialog-cmdk input');
           return { value: i ? i.value : null, focused: !!i && document.activeElement === i }; }")

(deftest esc-then-the-search-opened-leaves-it-as-it-is
  ;; the editor still open, more typed in it; the search button, a click
  ;; outside the editor, which saves that and leaves once it's saved
  (testing "Esc in block B, its save's reply held; typing more, the search opened (its button) and typing there; then the reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "Escape")
      (util/press-seq "fresh" {:delay 10})
      (w/click "#search-button")
      (is (ui-is? "the search open" {"search" true})
          (format "the button opens the search (%s)" (pr-str (ui-state))))
      (util/wait-for-page-fn! "the search's input focused"
                              (str "() => (" search-input-js ")().focused") nil)
      (util/press-seq "gam" {:delay 10})
      ;; the worker answers Esc's save, then, a while later, the click's
      (util/page-value "release the first reply held" "() => { setTimeout(() => window.__e2eReplies.releaseFirst(), 0); }" nil)
      (frames! 10)
      (release-and-settle!)
      (is (= {"selected" [] "search" true} (select-keys (ui-state) ["selected" "search"]))
          (format "the reply in, the search still open, nothing selected behind it (%s)" (pr-str (ui-state))))
      (is (= {"value" "gam" "focused" true} (util/page-value "the search's input" search-input-js nil))
          "what's typed in the search is there, its input focused")
      (is (= "beta editedfresh" (db-title b)) "block B's text, all of it, is saved"))))

;; ---------------------------------------------------------------------------
;; Nothing done meanwhile: the select, as ever

(def ^:private focus-cancel-js
  "Focuses the open dialog's Cancel button; returns whether there's one."
  "() => { const b = [...document.querySelectorAll('[role=dialog] button')]
                       .find((b) => b.textContent.trim() === 'Cancel');
           if (b) b.focus();
           return !!b && document.activeElement === b; }")

(deftest esc-then-a-dialog-opened-and-closed-leaves-the-editor-selecting-nothing
  ;; by keys only: an Esc or a click outside would be the editor's own
  ;; (Esc selects, a click leaves), the dialog opened meanwhile or not
  (testing "Esc in block B, its save's reply held; a dialog opened (Ctrl/Cmd+M) and closed with its Cancel button (focus, Space); then the reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "Escape")
      (k/press "ControlOrMeta+m" {:delay 10})
      (util/wait-for-page-fn! "a dialog open" "() => !!document.querySelector('[role=dialog]')" nil)
      (frames! 5)
      (is (util/page-value "focus the dialog's Cancel button" focus-cancel-js nil)
          "the dialog's Cancel button has the focus")
      (k/press "Space" {:delay 10})
      (util/wait-for-page-fn! "no dialog open" "() => !document.querySelector('[role=dialog]')" nil)
      (frames! 10)
      (is (= {"editor" b "selected" []} (select-keys (ui-state) ["editor" "selected"]))
          "the dialog closed, block B is still in its edit, nothing selected")
      (release-and-settle!)
      (is (ui-is? "no editor, nothing selected" {"editor" nil "selected" []})
          (format "the reply in, the editor leaves block B's edit, selecting nothing (%s)" (pr-str (ui-state))))
      (is (= "beta edited" (db-title b)) "block B's text is saved"))))

(deftest esc-and-nothing-else-selects-the-block-once-the-reply-is-in
  (testing "Esc in block B, its save's reply held; nothing else; then the reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "Escape")
      (frames! 10)
      (release-and-settle!)
      (is (ui-is? (format "no editor, block %s selected" b) {"editor" nil "selected" [b]})
          (format "the reply in, Esc leaves the editor and selects the block (%s)" (pr-str (ui-state))))
      (is (= "beta edited" (db-title b)) "block B's text is saved"))))

(deftest cmd-k-selects-the-block-behind-its-search-once-the-reply-is-in
  ;; Cmd+K is an Esc that opens the search: that search is its own
  (testing "Cmd+K in block B, its save's reply held; then the reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (typed-then-held! b "beta" " edited" "ControlOrMeta+k")
      (is (ui-is? "the search open" {"search" true})
          (format "Cmd+K opens the search (%s)" (pr-str (ui-state))))
      (frames! 10)
      (release-and-settle!)
      (is (ui-is? (format "no editor, block %s selected behind the search" b) {"editor" nil "selected" [b] "search" true})
          (format "the reply in, the search still open, block B selected behind it (%s)" (pr-str (ui-state))))
      (is (= "beta edited" (db-title b)) "block B's text is saved"))))

(deftest cmd-k-with-text-to-save-selects-the-block-behind-its-search
  ;; as the user has it: no reply held
  (testing "Cmd+K in block B, text typed in it not saved yet"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (edit-at-end! b "beta")
      (mark! false)
      (util/press-seq " edited" {:delay 10})
      (k/press "ControlOrMeta+k" {:delay 10})
      (is (ui-is? "the search open" {"search" true})
          (format "Cmd+K opens the search (%s)" (pr-str (ui-state))))
      (wait-for-quiet!)
      (frames! 10)
      (is (ui-is? (format "no editor, block %s selected behind the search" b) {"editor" nil "selected" [b] "search" true})
          (format "the save in, the search still open, block B selected behind it (%s)" (pr-str (ui-state))))
      (is (= "beta edited" (db-title b)) "block B's text is saved"))))

(defn- press-at-once!
  "Keydowns on the editor in one task, before the worker has the save, as
  in `tag-basic-test`: `inits`, their KeyboardEvent inits as JS. (Keys
  pressed one by one, slow-mo apart, come after the worker has put the
  save in the UI's db: Esc then has nothing to save, nor waits.)"
  [inits]
  (util/page-value "keys pressed at once"
                   (format "() => { const el = document.querySelector('%s');
                                    for (const init of [%s])
                                      el.dispatchEvent(new KeyboardEvent('keydown', Object.assign({bubbles: true, cancelable: true}, init))); }"
                           util/editor-q (string/join ", " inits))
                   nil))

(deftest arrow-down-then-esc-selects-the-block-moved-to-once-the-reply-is-in
  ;; the arrow key came first: the block it moves to is where Esc was
  ;; pressed (as in `tag-basic-test`, the replies not held)
  (testing "ArrowDown then Esc at once in block A, its save's reply held; then the reply"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (edit-at-end! a "alpha")
      (mark! true)
      (util/press-seq " edited" {:delay 10})
      (press-at-once! ["{key: 'ArrowDown', code: 'ArrowDown', keyCode: 40}" "{key: 'Escape', code: 'Escape'}"])
      (frames! 3)
      (let [{:strs [sent delivered]} (replies)]
        (is (< delivered sent) "the block's save was sent, its reply not in yet"))
      (is (= a (get (ui-state) "editor"))
          "while the save's reply is held, the editor is still on the block")
      (frames! 10)
      (release-and-settle!)
      (is (ui-is? (format "no editor, block %s, moved to, selected" b) {"editor" nil "selected" [b]})
          (format "the reply in, the arrow moves to the block below and Esc selects it (%s)" (pr-str (ui-state))))
      (is (= "alpha edited" (db-title a)) "block A's text is saved"))))

(defn- arrows-down-then-esc-select-the-block-moved-to!
  "ArrowDown `n` times then Esc, at once, in block A, its save's reply
  held: the first arrow moves to the block below once the save lands, the
  others, queued on the same save, find the editor gone from A; then the
  Esc selects the block moved to."
  [n]
  (let [[a b] (blocks! ["alpha" "beta" "gamma" "delta"])]
    (edit-at-end! a "alpha")
    (mark! true)
    (util/press-seq " edited" {:delay 10})
    (press-at-once! (concat (repeat n "{key: 'ArrowDown', code: 'ArrowDown', keyCode: 40}")
                            ["{key: 'Escape', code: 'Escape'}"]))
    (frames! 3)
    (let [{:strs [sent delivered]} (replies)]
      (is (< delivered sent) "the block's save was sent, its reply not in yet"))
    (is (= a (get (ui-state) "editor"))
        "while the save's reply is held, the editor is still on the block")
    (frames! 10)
    (release-and-settle!)
    (is (ui-is? (format "no editor, block %s, moved to, selected" b) {"editor" nil "selected" [b]})
        (format "the reply in, the arrows move to the block below and Esc selects it (%s)" (pr-str (ui-state))))
    (is (= "alpha edited" (db-title a)) "block A's text is saved")))

(deftest arrow-down-twice-then-esc-selects-the-block-moved-to-once-the-reply-is-in
  (testing "ArrowDown twice then Esc at once in block A, its save's reply held; then the reply"
    (arrows-down-then-esc-select-the-block-moved-to! 2)))

(deftest arrow-down-three-times-then-esc-selects-the-block-moved-to-once-the-reply-is-in
  (testing "ArrowDown three times then Esc at once in block A, its save's reply held; then the reply"
    (arrows-down-then-esc-select-the-block-moved-to! 3)))
