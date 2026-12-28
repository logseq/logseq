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
  the undo is done, it's in that editor and saved, the same steps in the
  history. The editor stays usable while the save is held, and nothing is
  undone until it's in. These tests hold the db worker's replies to the
  saves of a block's text, as a busy worker would be late with them. (The
  harness is `leave-paths-rest-save-reply-basic-test`'s.)"
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.playwright-page :as pw-page]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import [com.microsoft.playwright Keyboard$TypeOptions]))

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
  `leave-edit-save-reply-basic-test`.)"
  "(() => {
     const s = window.__e2eReplies = { hold: false, saves: false, sent: 0, delivered: 0, held: [],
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
           ids.set(m.id, { save: args.includes('save-block') });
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
         const op = ids.get(id);
         const deliver = () => { if (ids.delete(id)) s.delivered++; call(); };
         if (s.hold && (!s.saves || op.save)) s.held.push(deliver); else deliver();
       }, opts);
     };
     s.release = () => { s.hold = false; s.saves = false; s.mark = s.seq;
                         for (const deliver of s.held.splice(0)) deliver(); };
   })();")

(defn- with-held-replies
  [f]
  (.addInitScript (w/get-page) hold-replies-js)
  (pw-page/reload-and-wait-app-ready! "undo-pending-save: worker replies that can be held")
  (assert/assert-graph-loaded?)
  (f))

(defn- release-held-replies
  "However the test ends, what's held goes through: the next test's page,
  and the graph's validation, need the db worker."
  [f]
  (try
    (f)
    (finally
      (util/page-value "release what's held" "() => window.__e2eReplies.release()" nil))))

(use-fixtures :once fixtures/open-page with-held-replies)

(use-fixtures :each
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
  :saves, those to the saves of a block's text only."
  [hold]
  (util/page-value "mark what's sent from here on, and hold the db worker's replies if asked"
                   "(hold) => { const s = window.__e2eReplies; s.mark = s.seq;
                                if (hold) { s.hold = true; s.saves = hold === 'saves'; } }"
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
                                   if (s.hold || s.held.length > 0 || s.delivered !== s.sent) return false;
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
  and the editor is still on block `id`, its text `value`."
  [id value]
  (util/wait-for-page-fn! "a reply held" "() => window.__e2eReplies.held.length > 0" nil)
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
  text typed, or `[key n]`, a key pressed `n` times. With `held?`, the
  reply to Esc's save held until then: the editor is still open, the text
  typed in it, the keys pressed there; without, each key's undo or redo
  done before the next step. Returns what's observed once all is in and
  the editor's text saved, then after each of `then` pressed (each
  `[key n]`), and the blocks' ids."
  [held? steps & [then]]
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
      (if (string? step)
        (type! step)
        (let [[key n] step]
          (presses! key n)
          ;; the save quick, the undo is done at once: what's typed next
          ;; is typed after it (on a busy machine, the undo's own reply is
          ;; late, and the keys typed meanwhile go to the editor it replaces)
          (when-not held?
            (settled!)))))
    (when held?
      (frames! 10)
      (is (= "beta one two three" (db-title b)) "while the save's reply is held, nothing is undone")
      (is (= {"editor" b "value" (apply str "beta one two three" (filter string? steps))}
             (select-keys (ui-state) ["editor" "value"]))
          "while the save's reply is held, the editor is still open, all the text typed in it")
      (release!))
    (settled!)
    (saved!)
    (let [first-seen (observed ids)]
      {:ids ids
       :seen (into [first-seen]
                   (for [[key n] then]
                     (do (presses! key n)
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
  the block the editor is on; and its text, if `want` has it)."
  ([keys then want]
   (same-as-the-fast-save! (cons "fresh" keys) then want :steps))
  ([steps then want _]
   (let [control (:seen (esc-then! false steps then))
         ;; on a page of its own
         _ (fixtures/create-page)
         held (:seen (esc-then! true steps then))]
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
