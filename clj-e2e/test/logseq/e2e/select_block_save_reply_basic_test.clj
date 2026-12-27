(ns logseq.e2e.select-block-save-reply-basic-test
  "Shift+Up on the first line of the block being edited saves the block,
  leaves the editor and selects the block once that save has landed; each
  Shift+Up after it adds the block above to the selection. Shift+Down, from
  the last line, does the same downwards. A select key pressed while the
  save of the block a key before it selects is still on its way acts once
  that block is selected: the keys select what they select when the save is
  quick, not that same block again, and what's selected then stays.
  These tests hold the db worker's replies to outliner ops, as a busy worker
  would be late with them, press the keys right after typing in a block,
  then let the replies through. The controls press each key only once the
  one before has made its selection, as when the save is quick."
  (:require [clojure.test :refer [deftest is testing use-fixtures]]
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
  `window.__e2eReplies.hold` is true, until `release()`. Every other message
  goes through, including the worker's broadcast of a transaction, which
  puts it in the UI's db and comes before its reply. It also notes every
  message to and from a worker by animation frame (`frame`, `busy`), and
  every request still waiting for its reply (`pending`, numbered), for
  `wait-for-quiet!`. (As in `new-block-save-reply-basic-test`.) And it notes
  each arrow key pressed, with how many outliner ops were sent before the
  app handled it (`keys`); `failFirst()` lets the held replies through as
  `release()` does, but the first as the worker's reply to a request it
  failed."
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
         // the reply of a request the worker failed: an error, as data
         deliver.fail = () => {
           if (ids.delete(id)) s.delivered++;
           s.pending.delete(id); s.busy = s.frame;
           fn.call(self, { data: { id, type: 'RAW',
                                   value: '[\"^ \",\"~:ex-message\",\"e2e: the save failed\",\"~:ex-data\",[\"^ \",\"~:e2e\",true]]' } });
         };
         if (s.hold) s.held.push(deliver); else deliver();
       }, opts);
     };
     s.release = () => { s.hold = false; s.mark = s.seq; for (const deliver of s.held.splice(0)) deliver(); };
     s.failFirst = () => {
       s.hold = false; s.mark = s.seq;
       const [first, ...rest] = s.held.splice(0);
       if (first) first.fail();
       for (const deliver of rest) deliver();
     };
     // each arrow key, with the outliner ops sent before the app handles it
     s.keys = [];
     window.addEventListener('keydown', (e) => {
       if (e.key === 'ArrowUp' || e.key === 'ArrowDown') s.keys.push({ key: e.key, sent: s.sent });
     }, true);
   })();")

(defn- with-held-replies
  [f]
  (.addInitScript (w/get-page) hold-replies-js)
  (pw-page/reload-and-wait-app-ready! "select-block-save-reply: worker replies that can be held")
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

(def ^:private selection-js
  "The block the editor is on, null while there's no editor, and the ids of
  the selected blocks in the order they show, not counting those inside
  another selected block."
  "() => {
     const e = document.querySelector('.editor-wrapper textarea');
     const selected = [...document.querySelectorAll('.ls-block.selected[blockid]')]
       .filter(b => !b.parentElement.closest('.ls-block.selected'))
       .map(b => b.getAttribute('blockid'));
     return { editor: e && e.id.startsWith('edit-block-') ? e.id.slice('edit-block-'.length) : null,
              selected: [...new Set(selected)] };
   }")

(defn- selection
  []
  (util/page-value "the editor and the selected blocks" selection-js nil))

(defn- selection-is?
  "Waits, for `timeout-ms` at most, until no editor is open and the blocks
  selected are `ids`, in that order. Returns whether they are."
  [what ids & {:keys [timeout-ms] :or {timeout-ms 10000}}]
  (util/wait-for-page-fn what
                         (str "(ids) => { const s = (" selection-js ")();
                                          return s.editor === null && JSON.stringify(s.selected) === JSON.stringify(ids); }")
                         (vec ids)
                         :timeout-ms timeout-ms))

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
  "Marks what's sent from here on for `wait-for-quiet!`, forgets the arrow
  keys pressed before, and holds the db worker's replies to outliner ops
  from here on with `hold?`."
  [hold?]
  (util/page-value "mark what's sent from here on, and hold the db worker's replies if asked"
                   "(hold) => { const s = window.__e2eReplies; s.mark = s.seq; s.keys = []; if (hold) s.hold = true; }"
                   (boolean hold?)))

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

(defn- db-title
  "The block's title in the UI's db. The read goes through the db worker,
  after every call the app made to it before."
  [id]
  (util/page-value "start reading the block's title"
                   "(id) => { window.__e2eTitle = undefined;
                              window.logseq.api.get_block(id).then(
                                (b) => { window.__e2eTitle = { title: b ? (b.title ?? null) : null }; },
                                (e) => { window.__e2eTitle = { error: String(e) }; }); }"
                   id)
  (util/wait-for-page-fn! "the block's title read" "() => window.__e2eTitle !== undefined" nil)
  (let [{:strs [title error]} (util/page-value "the block's title" "() => window.__e2eTitle" nil)]
    (when error
      (throw (ex-info (str "reading the block's title failed: " error) {:id id})))
    title))

(defn- blocks!
  "The page's blocks with `titles`, saved, and no editor. Returns their ids,
  in the order they show."
  [titles]
  (b/new-blocks titles)
  (mark! false)
  ;; Esc saves the last block
  (util/exit-edit)
  (wait-for-quiet!)
  (let [ids (util/page-value "the page's blocks" page-block-ids-js nil)]
    (is (= titles (mapv db-title ids)) "the blocks saved before the edit")
    ids))

(defn- edit-unsaved!
  "Edits block `id`, its saved text `saved`, puts the caret at its end (at
  its start with `at-start?`), and types `typed` there. With `hold?`, the db
  worker's replies to outliner ops are held from before the typing: the text
  typed isn't in the db then. Returns the outliner ops sent before the
  typing."
  [id saved typed & {:keys [hold? at-start?]}]
  (w/click (format ".ls-block[blockid=\"%s\"] .block-content" id))
  (util/wait-for-page-fn! "the block edited, its saved text in the editor"
                          "([id, value]) => { const e = document.querySelector('.editor-wrapper textarea');
                                              return !!e && e.id === 'edit-block-' + id && e.value === value; }"
                          [id saved])
  (if at-start? (util/move-cursor-to-start) (util/move-cursor-to-end))
  (util/wait-for-page-fn! "the caret where the typing goes"
                          "(at) => { const e = document.querySelector('.editor-wrapper textarea');
                                     const p = at === 'start' ? 0 : e.value.length;
                                     return e.selectionStart === p && e.selectionEnd === p; }"
                          (if at-start? "start" "end"))
  (let [{:strs [sent]} (replies)]
    (mark! hold?)
    (util/press-seq typed {:delay 10})
    sent))

(defn- press!
  "Presses each key of `ks`. With `settled`, what each press selects, each
  press waits until the one before has made its selection, as when the save
  is quick."
  [ks & {:keys [settled]}]
  (doseq [[i key] (map-indexed vector ks)]
    (k/press key {:delay 20})
    (when settled
      (util/wait-for-page-fn!
       (format "%s, key %d of %d: blocks %s selected, no editor" key (inc i) (count ks) (nth settled i))
       (str "(ids) => { const s = (" selection-js ")();
                        return s.editor === null && JSON.stringify(s.selected) === JSON.stringify(ids); }")
       (nth settled i)))))

(defn- keys-held!
  "After the keys of a test pressed with the db worker's replies held, from
  `sent-before` outliner ops sent before the typing: checks that the
  block's save was sent and isn't answered, and that the keys were
  pressed, `n` of them. Returns whether the first key came before any save
  of the typing (the editor saves the text typed when the typing pauses),
  so that its own save is the one held."
  [sent-before n]
  (let [{:strs [sent delivered]} (replies)
        ks (util/page-value "the arrow keys pressed" "() => window.__e2eReplies.keys" nil)
        first-key-saves? (= sent-before (get (first ks) "sent"))]
    (is (= n (count ks)) "the keys pressed")
    (is (> sent sent-before) "the block's save was sent to the db worker")
    (is (< delivered sent) "the worker's reply to the save isn't delivered yet after the keys")
    (when-not first-key-saves?
      (println "E2E-NOTE: the typing was saved before the first key, its text in the UI's db then: no key waited for the save"))
    first-key-saves?))

(defn- keys-select-after-late-reply!
  "Edits block `id`, typing `typed` into it, and presses the keys `ks` right
  after, the db worker's replies held. While held, the save was sent and
  isn't answered: the block is still edited and nothing is selected, as for
  one press. Once the replies are let through, the blocks selected are
  `want`, and they stay selected. The block's text typed is saved."
  [id saved typed ks want & {:keys [at-start?]}]
  (let [sent-before (edit-unsaved! id saved typed :hold? true :at-start? at-start?)]
    (press! ks)
    (frames! 3)
    (when (keys-held! sent-before (count ks))
      (is (= {"editor" id "selected" []} (selection))
          "while the save's reply is held, the block is still edited and nothing is selected yet"))
    (release!)
    (wait-for-quiet!)
    (is (selection-is? (format "once the reply is in, blocks %s selected, no editor" want) want)
        (format "%s pressed during the save selects %s, as when the save is quick (selected: %s)"
                ks want (pr-str (selection))))
    (frames! 10)
    (wait-for-quiet!)
    (is (= {"editor" nil "selected" want} (selection))
        "the selection stays: no late selection of the edited block alone")
    (is (= (if at-start? (str typed saved) (str saved typed)) (db-title id))
        "the block's text typed is saved")))

(defn- keys-select-with-quick-save!
  "The control: as `keys-select-after-late-reply!`, but the replies come
  when the worker sends them, and each key is pressed once the one before
  has made its selection, `settled` (the last of it the selection wanted)."
  [id saved typed ks settled & {:keys [at-start?]}]
  (edit-unsaved! id saved typed :at-start? at-start?)
  (press! ks :settled settled)
  (wait-for-quiet!)
  (frames! 10)
  (is (= {"editor" nil "selected" (last settled)} (selection))
      "the selection stays once the app is quiet")
  (is (= (if at-start? (str typed saved) (str saved typed)) (db-title id))
      "the block's text typed is saved"))

(defn- in-ui-db!
  "Waits until the UI's db has `text` as block `id`'s title: the worker's
  broadcast of the block's save, which comes before its reply, is in. A
  key or click then finds the text saved, with no save to wait for."
  [id text]
  (let [deadline (+ (System/currentTimeMillis) util/ui-settle-timeout-ms)]
    (loop []
      (let [title (db-title id)]
        (cond
          (= text title) true
          (> (System/currentTimeMillis) deadline)
          (throw (ex-info (format "the UI's db doesn't have %s as the block's title (it has %s)"
                                  (pr-str text) (pr-str title))
                          {:id id}))
          :else (do (Thread/sleep 50) (recur)))))))

(def ^:private editor-js
  "The block the editor is on, its text and its text selection, or null
  while there's no editor."
  "() => {
     const e = document.querySelector('.editor-wrapper textarea');
     return e && e.id.startsWith('edit-block-')
       ? { id: e.id.slice('edit-block-'.length), value: e.value, start: e.selectionStart, end: e.selectionEnd }
       : null;
   }")

(defn- editor
  []
  (util/page-value "the editor" editor-js nil))

(defn- edit-other!
  "Clicks block `id`, its saved text `saved`, and waits for its editor; puts
  the caret at offset `at`."
  [id saved at]
  (w/click (format ".ls-block[blockid=\"%s\"] .block-content" id))
  (util/wait-for-page-fn! "the other block edited, its saved text in the editor"
                          (str "([id, value]) => { const e = (" editor-js ")(); return !!e && e.id === id && e.value === value; }")
                          [id saved])
  (util/page-value "the caret in the other block"
                   "(at) => { const e = document.querySelector('.editor-wrapper textarea'); e.focus(); e.setSelectionRange(at, at); }"
                   at)
  (util/wait-for-page-fn! "the caret in the other block"
                          "(at) => { const e = document.querySelector('.editor-wrapper textarea');
                                     return e.selectionStart === at && e.selectionEnd === at; }"
                          at))

(defn- select-key-pending!
  "Blocks `titles`, saved; edits the first of `editing` (an index), types
  `typed` at its end, and presses `ks` right after, the db worker's replies
  held: the first key waits for the block's save to select it. Waits until
  the UI's db has the text typed. Returns the blocks' ids."
  [titles editing typed ks]
  (let [ids (blocks! titles)
        id (nth ids editing)
        saved (nth titles editing)
        sent-before (edit-unsaved! id saved typed :hold? true)]
    (press! ks)
    (frames! 3)
    (when (keys-held! sent-before (count ks))
      (is (= {"editor" id "selected" []} (selection))
          "while the save's reply is held, the block is still edited and nothing is selected yet"))
    (in-ui-db! id (str saved typed))
    ids))

(def ^:private up-up ["Shift+ArrowUp" "Shift+ArrowUp"])
(def ^:private down-down ["Shift+ArrowDown" "Shift+ArrowDown"])
(def ^:private up-down ["Shift+ArrowUp" "Shift+ArrowDown"])
(def ^:private alt-up-up ["Alt+ArrowUp" "Alt+ArrowUp"])

(deftest shift-up-twice-while-the-save-reply-is-held-selects-two-blocks
  (testing "Shift+Up twice at the end of the last block, right after typing in it"
    (let [[_b1 b2 b3] (blocks! ["b1" "b2" "b3"])]
      (keys-select-after-late-reply! b3 "b3" " edited" up-up [b2 b3]))))

(deftest shift-up-three-times-while-the-save-reply-is-held-selects-three-blocks
  (testing "Shift+Up three times at the end of the last block, right after typing in it"
    (let [[b1 b2 b3] (blocks! ["b1" "b2" "b3"])]
      (keys-select-after-late-reply! b3 "b3" " edited" (repeat 3 "Shift+ArrowUp") [b1 b2 b3]))))

(deftest shift-up-once-while-the-save-reply-is-held-selects-the-block
  (testing "Shift+Up once at the end of the last block, right after typing in it"
    (let [[_b1 _b2 b3] (blocks! ["b1" "b2" "b3"])]
      (keys-select-after-late-reply! b3 "b3" " edited" ["Shift+ArrowUp"] [b3]))))

(deftest shift-down-twice-while-the-save-reply-is-held-selects-two-blocks
  (testing "Shift+Down twice at the end of the first block, right after typing in it"
    (let [[b1 b2 _b3] (blocks! ["b1" "b2" "b3"])]
      (keys-select-after-late-reply! b1 "b1" " edited" down-down [b1 b2]))))

(deftest shift-up-then-shift-down-on-a-first-line-while-the-save-reply-is-held
  ;; in the editor, Shift+Down from the first of two lines selects text; once
  ;; Shift+Up has selected the block, it adds the block below
  (testing "Shift+Up then Shift+Down on the first line of a two-line block, right after typing in it"
    (let [[_b1 b2 b3] (blocks! ["b1" "b2\nsecond line" "b3"])]
      (keys-select-after-late-reply! b2 "b2\nsecond line" "edited " up-down [b2 b3] :at-start? true))))

(deftest alt-up-twice-while-the-save-reply-is-held-selects-two-blocks
  (testing "Alt+Up twice at the end of the last block, right after typing in it"
    (let [[_b1 b2 b3] (blocks! ["b1" "b2" "b3"])]
      (keys-select-after-late-reply! b3 "b3" " edited" alt-up-up [b2 b3]))))

(deftest shift-up-twice-with-a-quick-save
  (testing "Shift+Up twice at the end of the last block, each once the one before has selected"
    (let [[_b1 b2 b3] (blocks! ["b1" "b2" "b3"])]
      (keys-select-with-quick-save! b3 "b3" " edited" up-up [[b3] [b2 b3]]))))

(deftest shift-up-three-times-with-a-quick-save
  (testing "Shift+Up three times at the end of the last block, each once the one before has selected"
    (let [[b1 b2 b3] (blocks! ["b1" "b2" "b3"])]
      (keys-select-with-quick-save! b3 "b3" " edited" (repeat 3 "Shift+ArrowUp") [[b3] [b2 b3] [b1 b2 b3]]))))

(deftest shift-down-twice-with-a-quick-save
  (testing "Shift+Down twice at the end of the first block, each once the one before has selected"
    (let [[b1 b2 _b3] (blocks! ["b1" "b2" "b3"])]
      (keys-select-with-quick-save! b1 "b1" " edited" down-down [[b1] [b1 b2]]))))

(deftest shift-up-then-shift-down-on-a-first-line-with-a-quick-save
  (testing "Shift+Up then Shift+Down on the first line of a two-line block, each once the one before has selected"
    (let [[_b1 b2 b3] (blocks! ["b1" "b2\nsecond line" "b3"])]
      (keys-select-with-quick-save! b2 "b2\nsecond line" "edited " up-down [[b2] [b2 b3]] :at-start? true))))

(deftest alt-up-twice-with-a-quick-save
  (testing "Alt+Up twice at the end of the last block, each once the one before has selected"
    (let [[_b1 b2 b3] (blocks! ["b1" "b2" "b3"])]
      (keys-select-with-quick-save! b3 "b3" " edited" alt-up-up [[b3] [b2 b3]]))))

(def ^:private three-lines "line one\nline two\nline three")

(deftest shift-up-in-another-block-while-the-first-save-reply-is-held-saves-and-selects-that-block
  ;; Shift+Up in "alpha", its save's reply held; then a click into the other
  ;; block, typing at its start and Shift+Up there, the reply let through
  ;; right after, before the editor would save that typing on its own
  (testing "Shift+Up, then another block edited, typed in and Shift+Up there, before the first reply"
    (let [[a b] (select-key-pending! ["alpha" three-lines] 0 " edited" ["Shift+ArrowUp"])]
      (edit-other! b three-lines 0)
      (util/press-seq "fresh " {:delay 10})
      (k/press "Shift+ArrowUp" {:delay 20})
      (release!)
      (wait-for-quiet!)
      (is (selection-is? (format "once the replies are in, block %s selected, no editor" b) [b])
          (format "the other block's Shift+Up selects it, as with no save on its way (selected: %s)"
                  (pr-str (selection))))
      (frames! 10)
      (wait-for-quiet!)
      (is (= {"editor" nil "selected" [b]} (selection)) "the selection stays")
      (is (= (str "fresh " three-lines) (db-title b)) "the text typed in the other block is saved")
      (is (= "alpha edited" (db-title a)) "the first block's text is saved"))))

(deftest shift-up-in-the-middle-of-another-block-while-the-first-save-reply-is-held-selects-text-there
  (testing "Shift+Up, then another block edited and Shift+Up on its second line, before the first reply"
    (let [[a b] (select-key-pending! ["alpha" three-lines] 0 " edited" ["Shift+ArrowUp"])]
      ;; the caret after "line" on the second line
      (edit-other! b three-lines 13)
      (k/press "Shift+ArrowUp" {:delay 20})
      (is (util/wait-for-page-fn "the other block's text selected up to the line above, at once"
                                 (str "(id) => { const e = (" editor-js ")(); return !!e && e.id === id && e.start === 4 && e.end === 13; }")
                                 b
                                 :timeout-ms 5000)
          (format "Shift+Up on the second line selects the text up to the line above at once, as with no save on its way (editor: %s)"
                  (pr-str (editor))))
      (release!)
      (wait-for-quiet!)
      (frames! 10)
      (is (= {"id" b "value" three-lines "start" 4 "end" 13} (editor))
          "the first block's reply doesn't close the other block's editor, nor change its text selection")
      (is (= [] (get (selection) "selected")) "no block selected")
      (is (= "alpha edited" (db-title a)) "the first block's text is saved")
      (util/exit-edit))))

(deftest click-into-another-block-while-the-save-reply-is-held-keeps-that-edit
  ;; Shift+Up twice, the second waiting for the first; then a click into the
  ;; other block and typing there, the reply let through right after
  (testing "Shift+Up twice, then another block edited and typed in, before the reply"
    (let [[a b] (select-key-pending! ["alpha" three-lines] 0 " edited" up-up)]
      (edit-other! b three-lines 0)
      (util/press-seq "typed " {:delay 10})
      (release!)
      (wait-for-quiet!)
      (frames! 10)
      (wait-for-quiet!)
      (is (= {"id" b "value" (str "typed " three-lines) "start" 6 "end" 6} (editor))
          "the reply to the first block's save doesn't close the other block's editor, nor lose what's typed there")
      (is (= [] (get (selection) "selected"))
          "nothing selected: the keys were for the first block's edit, left")
      (util/exit-edit)
      (wait-for-quiet!)
      (is (= (str "typed " three-lines) (db-title b)) "the text typed in the other block is saved")
      (is (= "alpha edited" (db-title a)) "the first block's text is saved"))))

(deftest esc-while-the-save-reply-is-held-and-a-key-waits-stays-as-esc-leaves-it
  ;; Shift+Up twice, the second waiting for the first; Esc then leaves the
  ;; editor, selecting the block (its text in the UI's db, Esc has no save to
  ;; wait for); the reply let through after
  (testing "Shift+Up twice, then Esc, before the reply"
    (let [[_b1 _b2 b3] (select-key-pending! ["b1" "b2" "b3"] 2 " edited" up-up)]
      (k/esc)
      (is (selection-is? "Esc: the block selected, no editor" [b3])
          (format "Esc leaves the editor and selects the block (selected: %s)" (pr-str (selection))))
      (release!)
      (wait-for-quiet!)
      (frames! 10)
      (wait-for-quiet!)
      (is (= {"editor" nil "selected" [b3]} (selection))
          "the reply changes nothing Esc left: the key waiting was for the edit Esc left")
      (is (= "b3 edited" (db-title b3)) "the block's text is saved"))))

(deftest select-keys-waiting-on-a-failed-save-select-from-the-editor-again
  ;; the worker fails the save: the first key doesn't select the block, and
  ;; the second, in the same edit still, does
  (testing "Shift+Up twice, the save's reply an error"
    (let [[_b1 _b2 b3] (select-key-pending! ["b1" "b2" "b3"] 2 " edited" up-up)]
      ;; the worker has the text before its reply to the save comes
      (util/wait-for-page-fn! "the reply to the save held" "() => window.__e2eReplies.held.length > 0" nil)
      (util/page-value "fail the first held reply, let the rest through"
                       "() => { setTimeout(() => window.__e2eReplies.failFirst(), 0); }" nil)
      (wait-for-quiet!)
      (is (selection-is? (format "once the failed reply is in, block %s selected, no editor" b3) [b3])
          (format "the second key, after the failed save, selects the block from the editor (selected: %s)"
                  (pr-str (selection))))
      (frames! 10)
      (wait-for-quiet!)
      (is (= {"editor" nil "selected" [b3]} (selection)) "the selection stays")
      (is (= "b3 edited" (db-title b3)) "the block's text is in the db"))))

(defn- shift-up-then-typing-held!
  "Edits block `id`, its saved text `saved`, types `typed` at its end, and
  presses Shift+Up, the db worker's replies held: the key waits for the
  block's save to select it. Then types `more` and presses the keys `ks`.
  Checks that the block is still edited then, with all the text typed, and
  nothing selected."
  [id saved typed more ks]
  (let [sent-before (edit-unsaved! id saved typed :hold? true)]
    (press! ["Shift+ArrowUp"])
    (util/press-seq more {:delay 10})
    (press! ks)
    (frames! 3)
    (when (keys-held! sent-before (inc (count ks)))
      (is (= {"editor" id "selected" []} (selection))
          "while the save's reply is held, the block is still edited and nothing is selected yet")
      (is (= (str saved typed more) (get (editor) "value"))
          "the text typed after the key is in the editor"))
    (let [{:strs [sent]} (replies)]
      (when (> sent (inc sent-before))
        (println (format "E2E-NOTE: %d outliner ops sent before the release, the first key's save one of them"
                         (- sent sent-before)))))))

(deftest text-typed-between-two-shift-ups-while-the-save-reply-is-held-is-saved
  ;; Shift+Up, its save's reply held; typing, and Shift+Up again; the reply
  ;; let through right after, before the editor would save that typing on
  ;; its own
  (testing "Shift+Up, typing, Shift+Up, before the reply"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (shift-up-then-typing-held! b "beta" " edited" "fresh" ["Shift+ArrowUp"])
      (release!)
      (wait-for-quiet!)
      (is (selection-is? (format "once the replies are in, blocks %s selected, no editor" [a b]) [a b])
          (format "the block selected once the text typed is saved, then the second Shift+Up adds the block above (selected: %s)"
                  (pr-str (selection))))
      (frames! 10)
      (wait-for-quiet!)
      (is (= {"editor" nil "selected" [a b]} (selection)) "the selection stays")
      (is (= "beta editedfresh" (db-title b)) "the text typed between the keys is saved"))))

(deftest text-typed-after-shift-up-while-the-save-reply-is-held-is-saved
  ;; Shift+Up, its save's reply held; typing; the reply let through right
  ;; after, before the editor would save that typing on its own
  (testing "Shift+Up, then typing, before the reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (shift-up-then-typing-held! b "beta" " edited" "fresh" [])
      (release!)
      (wait-for-quiet!)
      (is (selection-is? (format "once the replies are in, block %s selected, no editor" b) [b])
          (format "the block selected once the text typed is saved (selected: %s)" (pr-str (selection))))
      (frames! 10)
      (wait-for-quiet!)
      (is (= {"editor" nil "selected" [b]} (selection)) "the selection stays")
      (is (= "beta editedfresh" (db-title b)) "the text typed after the key is saved"))))
