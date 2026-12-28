(ns logseq.e2e.ime-click-another-block-basic-test
  "A click into another block while an IME composition is in progress in
  the block being edited: the click waits for the composition to end, the
  editor still open on the block and its text, as the composition's isn't
  the block's yet and nothing is saved mid-composition. Once it has ended
  (the browser commits it as the click takes the focus away, or the IME
  does), the block is saved with the text committed and the editor goes to
  the block clicked, unless the user has selected (or unselected) blocks
  meanwhile, even if as before again: that selection stays theirs. A
  composition that never ends holds nothing: the editor stays usable, and
  the user can go elsewhere.
  The composition is either Chromium's own IME, driven over the DevTools
  protocol (`Input.imeSetComposition`), as in
  `popup-ime-save-reply-basic-test`, or synthetic composition events, which
  end only when the test ends them. The db worker's replies to outliner ops
  can be held, as a busy worker would be late with them, and every op sent
  is noted, to tell what was saved and when."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.playwright-page :as pw-page]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import (com.google.gson JsonObject)))

(def ^:private hold-replies-js
  "Init script: notes the app's requests to the db worker to apply outliner
  ops (`ops`, each one's arguments as JSON) and their replies, and holds
  those replies, in order, while `window.__e2eReplies.hold` is true, until
  `release()`. Every other message goes through. It also notes every
  message to and from a worker by animation frame (`frame`, `busy`), and
  every request still waiting for its reply (`pending`), for
  `wait-for-quiet!`, and whether a composition is in progress in the page
  (`composing`). (As in `leave-edit-save-reply-basic-test`.)"
  "(() => {
     const s = window.__e2eReplies = { hold: false, sent: 0, delivered: 0, held: [], ops: [],
                                       frame: 0, busy: 0, seq: 0, mark: 0, pending: new Map(),
                                       composing: false };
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
         const args = m && m.type === 'APPLY' ? JSON.stringify(m.argumentList || []) : '';
         if (args.includes('thread-api/apply-outliner-ops')) {
           ids.add(m.id);
           s.sent++;
           s.ops.push(args);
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
         if (s.hold) s.held.push(deliver); else deliver();
       }, opts);
     };
     s.release = () => { s.hold = false; s.mark = s.seq; for (const deliver of s.held.splice(0)) deliver(); };
     window.addEventListener('compositionstart', () => { s.composing = true; }, true);
     window.addEventListener('compositionend', () => { s.composing = false; }, true);
   })();")

(def ^:private compose-js
  "A synthetic IME composition in the editor, now `text`: the first call
  starts it, in the editor focused then. As an IME does, the composition's
  text is in the textarea, after what was there before it, and each change
  fires `compositionupdate` and an `input` event that's composing."
  "(text) => {
     const s = window.__e2eIme || (window.__e2eIme = {});
     if (!s.el) {
       const e = document.querySelector('.editor-wrapper textarea');
       s.el = e; s.before = e.value;
       e.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true, data: '' }));
     }
     Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(s.el, s.before + text);
     s.el.setSelectionRange(s.el.value.length, s.el.value.length);
     s.el.dispatchEvent(new CompositionEvent('compositionupdate', { bubbles: true, data: text }));
     s.el.dispatchEvent(new InputEvent('input', { bubbles: true, data: text, isComposing: true,
                                                  inputType: 'insertCompositionText' }));
   }")

(def ^:private commit-js
  "The synthetic composition commits `text` and ends, in the textarea it
  began in, as an IME commits it: the text in place of the composition's,
  then `compositionend`. Returns whether that textarea was still in the
  page to end it in; if it wasn't, notes the composition left without
  its textarea (`window.__e2eImeLost`)."
  "(text) => {
     const s = window.__e2eIme;
     window.__e2eIme = null;
     if (!s || !s.el || !s.el.isConnected) { window.__e2eImeLost = true; return false; }
     Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(s.el, s.before + text);
     s.el.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: text }));
     return true;
   }")

(defn- compose!
  [text]
  (util/page-value "a synthetic composition in the editor" compose-js text))

(defn- commit!
  "Ends the synthetic composition, committing `text`; returns whether its
  textarea was there to end it in."
  [text]
  (util/page-value "the synthetic composition committed" commit-js text))

(defn- with-held-replies
  [f]
  (.addInitScript (w/get-page) hold-replies-js)
  (pw-page/reload-and-wait-app-ready! "ime-click-another-block: worker replies that can be held")
  (assert/assert-graph-loaded?)
  (f))

(defn- end-composition-and-release
  "However the test ends, what's held goes through, as the next test's
  page and the graph's validation need the db worker, and a synthetic
  composition left in progress ends. One whose textarea is gone can't: the
  app would take it as still in progress, so the page loads again."
  [f]
  (try
    (f)
    (finally
      (util/page-value "release what's held" "() => window.__e2eReplies.release()" nil)
      (when (or (and (util/page-value "a synthetic composition left" "() => !!window.__e2eIme" nil)
                     (not (commit! "")))
                (util/page-value "a synthetic composition left without its textarea" "() => !!window.__e2eImeLost" nil))
        (pw-page/reload-and-wait-app-ready! "ime-click-another-block: a composition left without its textarea")
        (assert/assert-graph-loaded?)))))

(use-fixtures :once fixtures/open-page with-held-replies)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph
  end-composition-and-release)

(def ^:private state-js
  "The block the editor is on, its text, whether a composition is in
  progress, and the ids of the selected blocks."
  "() => {
     const e = document.querySelector('.editor-wrapper textarea');
     const selected = [...document.querySelectorAll('.ls-block.selected[blockid]')]
       .map(b => b.getAttribute('blockid'));
     return { editor: e && e.id.startsWith('edit-block-') ? e.id.slice('edit-block-'.length) : null,
              value: e ? e.value : null,
              composing: window.__e2eReplies.composing,
              selected: [...new Set(selected)] };
   }")

(defn- ui-state
  []
  (util/page-value "the editor, the composition and the selected blocks" state-js nil))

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

(defn- ops-sent
  "The outliner ops the app sent the db worker, each one's arguments as
  JSON, in order."
  []
  (util/page-value "the outliner ops sent" "() => window.__e2eReplies.ops" nil))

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
  "Waits until every outliner op the app sent has its reply, every request
  the app sent a worker since the replies were last let through has its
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
  "Waits for `n` animation frames."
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

(defn- composing!
  "Starts a synthetic composition in the editor on block `id`, its text
  `value` before it, and composes \"n\", then \"ni\"; waits until it's in
  the editor."
  [id value]
  (compose! "n")
  (compose! "ni")
  (is (ui-is? "the composition in the editor" {"editor" id "value" (str value "ni") "composing" true})
      (format "the composition is in the editor (%s)" (pr-str (ui-state)))))

(defn- none-saved-with
  "Whether none of the outliner ops sent from the `n`th on has `text`."
  [n text]
  (not-any? #(string/includes? % text) (drop n (ops-sent))))

(defn- waits-mid-composition!
  "Checks that, a while after the click into block `clicked` mid-composition,
  the editor is still on block `id` with all its text, `value`, the
  composition still in progress, and nothing was sent to save it since the
  `n`th op."
  [id value clicked n]
  (frames! 10)
  (Thread/sleep 1000)
  (frames! 10)
  (let [s (ui-state)]
    (is (= {"editor" id "value" value "composing" true} (select-keys s ["editor" "value" "composing"]))
        (format "mid-composition, the click waits: the editor still on the block, all its text in it (%s)" (pr-str s)))
    (is (not= clicked (get s "editor")) "the block clicked isn't edited yet"))
  (is (= n (count (ops-sent))) "nothing saved mid-composition"))

;; ---------------------------------------------------------------------------
;; The composition ends after the click

(deftest a-click-into-another-block-mid-composition-goes-there-once-it-ends-with-the-text-saved
  (testing "a composition in block A, a click into block B, then the composition committed"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (edit-at-end! a "alpha")
      (let [n (count (ops-sent))]
        (composing! a "alpha")
        (w/click (block-content b))
        (waits-mid-composition! a "alphani" b n)
        (is (commit! "你好") "the composition's textarea is still there to end it in")
        (is (ui-is? (format "the editor on block %s, clicked" b) {"editor" b "value" "beta" "composing" false})
            (format "once the composition ends, the editor goes to the block clicked (%s)" (pr-str (ui-state))))
        (wait-for-quiet!)
        (frames! 10)
        (is (= "alpha你好" (db-title a)) "the block composed in has the text committed")
        (is (= "beta" (db-title b)) "the block clicked is as it was")
        (is (none-saved-with n "alphani") "nothing saved mid-composition")
        (is (= {"editor" b "value" "beta"} (select-keys (ui-state) ["editor" "value"]))
            "the editor stays on the block clicked")))))

(deftest the-latest-click-mid-composition-is-the-one-that-goes-on
  (testing "a composition in block A, a click into block B, then into block C, then the composition committed"
    (let [[a b c] (blocks! ["alpha" "beta" "gamma"])]
      (edit-at-end! a "alpha")
      (let [n (count (ops-sent))]
        (composing! a "alpha")
        (w/click (block-content b))
        (w/click (block-content c))
        (waits-mid-composition! a "alphani" c n)
        (is (commit! "你好") "the composition's textarea is still there to end it in")
        (is (ui-is? (format "the editor on block %s, clicked last" c) {"editor" c "value" "gamma" "composing" false})
            (format "once the composition ends, the editor goes to the block clicked last (%s)" (pr-str (ui-state))))
        (wait-for-quiet!)
        (frames! 10)
        (is (= {"editor" c "value" "gamma"} (select-keys (ui-state) ["editor" "value"]))
            "the editor stays on the block clicked last")
        (is (= "alpha你好" (db-title a)) "the block composed in has the text committed")))))

(defn- ctrl-click!
  "Ctrl/Cmd+click on block `id`: selects it, or unselects it if selected."
  [id]
  (.click (w/-query (block-content id))
          (doto (com.microsoft.playwright.Locator$ClickOptions.)
            (.setModifiers [com.microsoft.playwright.options.KeyboardModifier/CONTROLORMETA]))))

(deftest a-click-mid-composition-then-a-block-selected-keeps-that-selection-with-the-text-saved
  ;; the selection, made since, is where the user is: the click, late,
  ;; doesn't take them from it
  (testing "a composition in block A, a click into block B, block C selected (Ctrl/Cmd+click), then the composition committed"
    (let [[a b c] (blocks! ["alpha" "beta" "gamma"])]
      (edit-at-end! a "alpha")
      (let [n (count (ops-sent))]
        (composing! a "alpha")
        (w/click (block-content b))
        (ctrl-click! c)
        (is (ui-is? (format "block %s selected" c) {"selected" [c]})
            (format "the Ctrl/Cmd+click selects block C (%s)" (pr-str (ui-state))))
        (waits-mid-composition! a "alphani" b n)
        (is (commit! "你好") "the composition's textarea is still there to end it in")
        (wait-for-quiet!)
        (frames! 10)
        (let [s (ui-state)]
          (is (= {"selected" [c] "composing" false} (select-keys s ["selected" "composing"]))
              (format "once the composition ends, block C is still selected (%s)" (pr-str s)))
          (is (not= b (get s "editor")) (format "the editor doesn't go to block B (%s)" (pr-str s))))
        (is (= "alpha你好" (db-title a)) "the block composed in has the text committed")
        (is (= "beta" (db-title b)) "the block clicked is as it was")
        (is (none-saved-with n "alphani") "nothing saved mid-composition")))))

(deftest a-click-mid-composition-then-a-block-selected-and-unselected-goes-no-further-with-the-text-saved
  ;; nothing selected again, as at the click: the user went on all the same
  (testing "a composition in block A, a click into block B, block C selected, then unselected (Ctrl/Cmd+click twice), then the composition committed"
    (let [[a b c] (blocks! ["alpha" "beta" "gamma"])]
      (edit-at-end! a "alpha")
      (let [n (count (ops-sent))]
        (composing! a "alpha")
        (w/click (block-content b))
        (ctrl-click! c)
        (is (ui-is? (format "block %s selected" c) {"selected" [c]})
            (format "the first Ctrl/Cmd+click selects block C (%s)" (pr-str (ui-state))))
        (ctrl-click! c)
        (is (ui-is? "nothing selected" {"selected" []})
            (format "the second unselects it (%s)" (pr-str (ui-state))))
        (waits-mid-composition! a "alphani" b n)
        (is (commit! "你好") "the composition's textarea is still there to end it in")
        (wait-for-quiet!)
        (frames! 10)
        (let [s (ui-state)]
          (is (= {"editor" a "value" "alpha你好" "selected" [] "composing" false}
                 (select-keys s ["editor" "value" "selected" "composing"]))
              (format "once the composition ends, the editor doesn't go to block B: it stays on block A, nothing selected (%s)" (pr-str s))))
        (is (= "alpha你好" (db-title a)) "the block composed in has the text committed")
        (is (= "beta" (db-title b)) "the block clicked is as it was")
        (is (none-saved-with n "alphani") "nothing saved mid-composition")))))

(deftest a-click-mid-composition-with-a-save-on-its-way-saves-both
  ;; the db worker busy: the block's save, for text typed before the
  ;; composition, is on its way when the click comes
  (testing "typing in block A, its save's reply held, then a composition, a click into block B, the composition committed"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (edit-at-end! a "alpha")
      (mark! true)
      (let [n (count (ops-sent))]
        (util/press-seq " edited" {:delay 10})
        ;; the editor saves on its own a while after the last key
        (util/wait-for-page-fn! "the block's save sent" "(n) => window.__e2eReplies.ops.length > n" n)
        (let [n (count (ops-sent))]
          (composing! a "alpha edited")
          (w/click (block-content b))
          (waits-mid-composition! a "alpha editedni" b n)
          (is (commit! "你好") "the composition's textarea is still there to end it in")
          (is (ui-is? (format "the editor on block %s, clicked" b) {"editor" b "value" "beta" "composing" false})
              (format "once the composition ends, the editor goes to the block clicked (%s)" (pr-str (ui-state))))
          (release!)
          (wait-for-quiet!)
          (frames! 10)
          (is (= "alpha edited你好" (db-title a)) "the text typed and the text committed are saved")
          (is (none-saved-with n "alpha editedni") "nothing saved mid-composition")
          (is (= {"editor" b "value" "beta"} (select-keys (ui-state) ["editor" "value"]))
              "the editor stays on the block clicked"))))))

;; ---------------------------------------------------------------------------
;; Chromium's own IME: the click commits the composition

(defn- cdp-session
  []
  (.newCDPSession (.context (w/get-page)) (w/get-page)))

(defn- ime-compose!
  "The IME's composition, still in progress, is now `text`."
  [cdp text]
  (.send cdp "Input.imeSetComposition"
         (doto (JsonObject.)
           (.addProperty "text" ^String text)
           (.addProperty "selectionStart" (int (count text)))
           (.addProperty "selectionEnd" (int (count text))))))

(deftest a-click-into-another-block-mid-ime-composition-keeps-the-text-the-browser-commits
  (testing "Chromium's IME composing in block A, a click into block B"
    (let [[a b] (blocks! ["alpha" "beta"])
          cdp (cdp-session)]
      (try
        (edit-at-end! a "alpha")
        (let [n (count (ops-sent))]
          (ime-compose! cdp "n")
          (ime-compose! cdp "ni")
          (ime-compose! cdp "你好")
          (is (ui-is? "the composition in the editor" {"editor" a "value" "alpha你好" "composing" true})
              (format "the composition is in the editor (%s)" (pr-str (ui-state))))
          (is (= n (count (ops-sent))) "nothing saved mid-composition")
          (w/click (block-content b))
          (is (ui-is? (format "the editor on block %s, clicked" b) {"editor" b "value" "beta" "composing" false})
              (format "the click commits the composition and goes to the block clicked (%s)" (pr-str (ui-state))))
          (wait-for-quiet!)
          (frames! 10)
          (is (= "alpha你好" (db-title a)) "the block composed in has the text the browser committed")
          (is (= "beta" (db-title b)) "the block clicked is as it was")
          (is (= {"editor" b "value" "beta"} (select-keys (ui-state) ["editor" "value"]))
              "the editor stays on the block clicked"))
        (finally
          (.detach cdp))))))

;; ---------------------------------------------------------------------------
;; A composition that never ends holds nothing

(deftest a-composition-that-never-ends-holds-nothing
  (testing "a composition in block A that doesn't end, a click into block B; then the user goes to another page and back"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (edit-at-end! a "alpha")
      (let [n (count (ops-sent))]
        (composing! a "alpha")
        (w/click (block-content b))
        (waits-mid-composition! a "alphani" b n)
        ;; the editor is as usable as ever: the composition goes on
        (compose! "nih")
        (compose! "nihao")
        (Thread/sleep 1000)
        (frames! 10)
        (is (= {"editor" a "value" "alphanihao" "composing" true}
               (select-keys (ui-state) ["editor" "value" "composing"]))
            "the composition goes on in the editor, the click still waiting")
        (is (= "alpha" (db-title a)) "nothing saved mid-composition")
        ;; the user goes elsewhere: to the page before, then back; the
        ;; composition, never committed, is over with its editor
        (util/page-value "back to the page before" "() => { window.history.back(); }" nil)
        (util/wait-for-page-fn! "another page, no editor"
                                "(a) => !document.querySelector(`.ls-block[blockid='${a}']`) && !document.querySelector('.editor-wrapper textarea')"
                                a)
        (util/page-value "forward to the page left" "() => { window.history.forward(); }" nil)
        (util/wait-for-page-fn! "the page left shown again"
                                "(b) => !!document.querySelector(`.ls-block[blockid='${b}'] .block-content`)"
                                b)
        (frames! 10)
        (Thread/sleep 500)
        (is (not= b (get (ui-state) "editor")) "the click that waited doesn't go on later")
        ;; nothing is stuck: a click into block B edits it at once
        (w/click (block-content b))
        (is (ui-is? (format "the editor on block %s" b) {"editor" b "value" "beta"})
            (format "a click into another block edits it (%s)" (pr-str (ui-state))))
        (util/press-seq " edited" {:delay 10})
        (util/exit-edit)
        (wait-for-quiet!)
        (is (= "beta edited" (db-title b)) "and what's typed there is saved")
        (is (= "alpha" (db-title a)) "the composition never committed isn't saved")))))
