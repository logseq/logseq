(ns logseq.e2e.copy-block-ref-save-reply-basic-test
  "Copying a block ref saves the block being edited, and writes the ref to
  the clipboard. The ref is the block's uuid, known before the save, so the
  clipboard holds it at once: a paste right after the copy pastes that ref,
  not what the clipboard held before, even while the db worker is late with
  its reply to the save. These tests hold the worker's replies to outliner
  ops, as a busy worker would be late with them, copy a ref the way the user
  does (Ctrl/Cmd+C in the editor with no text selected, Ctrl/Cmd+Shift+E for
  an embed, \"Copy block ref\" in the bullet's menu), then read the
  clipboard while the reply is still held. Once it's let through, the block
  is saved, and the ref pasted in another block shows it."
  (:require [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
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
  `wait-for-quiet!`. (As in `new-block-save-reply-basic-test`.)"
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
         if (s.hold) s.held.push(deliver); else deliver();
       }, opts);
     };
     s.release = () => { s.hold = false; s.mark = s.seq; for (const deliver of s.held.splice(0)) deliver(); };
   })();")

(defn- with-held-replies
  [f]
  (.addInitScript (w/get-page) hold-replies-js)
  (pw-page/reload-and-wait-app-ready! "copy-block-ref-save-reply: worker replies that can be held")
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

(def ^:private editor-js
  "The editor's block id and its text, or null while there's no editor."
  "() => {
     const e = document.querySelector('.editor-wrapper textarea');
     return e && e.id.startsWith('edit-block-') ? { id: e.id.slice('edit-block-'.length), value: e.value } : null;
   }")

(defn- replies
  "What the app sent the db worker to apply outliner ops, and the replies
  delivered to it."
  []
  (util/page-value "outliner ops sent and answered"
                   "() => { const s = window.__e2eReplies;
                            return { sent: s.sent, delivered: s.delivered, held: s.held.length }; }"
                   nil))

(defn- hold!
  "Holds the db worker's replies to outliner ops from here on, and marks
  what's sent from here on for `wait-for-quiet!`."
  []
  (util/page-value "hold the db worker's replies"
                   "() => { const s = window.__e2eReplies; s.mark = s.seq; s.hold = true; }" nil))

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

(def ^:private clipboard-holds-js
  "True once the system clipboard reads `want`. A read is async, so each
  check starts one and looks at what the last one found."
  "(want) => {
     navigator.clipboard.readText().then(t => { window.__e2eClipboard = t; }, () => {});
     return window.__e2eClipboard === want;
   }")

(defn- clipboard-holds?
  "Waits, for `timeout-ms` at most, until the clipboard reads `want`.
  Returns whether it does."
  [what want & {:keys [timeout-ms] :or {timeout-ms 5000}}]
  (util/page-value "forget the clipboard read before" "() => { window.__e2eClipboard = undefined; }" nil)
  (util/wait-for-page-fn what clipboard-holds-js want :timeout-ms timeout-ms :poll-ms 20))

(defn- clipboard-text
  "What the clipboard reads now."
  []
  (util/page-value "read the clipboard"
                   "() => { window.__e2eClipboardNow = undefined;
                            navigator.clipboard.readText().then(t => { window.__e2eClipboardNow = { text: t }; },
                                                                (e) => { window.__e2eClipboardNow = { error: String(e) }; }); }"
                   nil)
  (util/wait-for-page-fn! "the clipboard read" "() => window.__e2eClipboardNow !== undefined" nil)
  (let [{:strs [text error]} (util/page-value "the clipboard's text" "() => window.__e2eClipboardNow" nil)]
    (when error
      (throw (ex-info (str "reading the clipboard failed: " error) {})))
    text))

(defn- set-clipboard!
  "Writes `text` to the clipboard, as a copy from somewhere else would, and
  waits until the clipboard reads it."
  [text]
  (util/page-value "write the sentinel to the clipboard"
                   "(text) => { navigator.clipboard.writeText(text); }" text)
  (when-not (clipboard-holds? "the clipboard holds the sentinel" text)
    (throw (ex-info "the clipboard doesn't hold the sentinel" {:text text}))))

(defn- ref-shows!
  "Pastes the ref copied, `block-ref`, into a new block, leaves the editor, and
  returns the text the ref shows in that block, once it shows any."
  [_id block-ref]
  (b/new-block "")
  (let [id (b/editing-block-id)]
    (b/paste-ref block-ref)
    (util/exit-edit)
    (util/wait-for-page-fn! "the pasted ref shown"
                            "(id) => { const a = document.querySelector(`.ls-block[blockid=\"${id}\"] a.page-ref`);
                                       return !!a && a.textContent.trim() !== ''; }"
                            id)
    (util/page-value "the text the pasted ref shows"
                     "(id) => document.querySelector(`.ls-block[blockid=\"${id}\"] a.page-ref`).textContent.trim()"
                     id)))

(defn- embed-shows!
  "Pastes the embed of block `id` copied into a new block, and returns the
  text the embed shows, once the page shows the block twice: itself, and
  the embed."
  [id _ref]
  (b/new-block "")
  (b/paste)
  (util/wait-for-page-fn! "the pasted embed shown"
                          "(id) => document.querySelectorAll(`.ls-page-blocks .ls-block[blockid=\"${id}\"]`).length === 2"
                          id)
  (util/page-value "the text the pasted embed shows"
                   "(id) => document.querySelectorAll(`.ls-page-blocks .ls-block[blockid=\"${id}\"]`)[1]
                              .querySelector('.block-content').innerText.trim()"
                   id))

(defn- edit-unsaved!
  "A new block with `saved` in it, saved, then edited again with `typed`
  typed at its end: its text now isn't in the db yet. Holds the db worker's
  replies before the typing, with `hold?`. Returns the block's id, and the
  outliner ops sent before the typing."
  [saved typed & {:keys [hold?]}]
  (b/new-block saved)
  (let [id (b/editing-block-id)]
    (util/page-value "mark what's sent from here on" "() => { const s = window.__e2eReplies; s.mark = s.seq; }" nil)
    ;; Esc saves the block
    (util/exit-edit)
    (wait-for-quiet!)
    (is (= saved (db-title id)) "the block's text saved before the copy")
    (w/click (format ".ls-block[blockid=\"%s\"] .block-content" id))
    (util/wait-for-page-fn! "the block edited again, its saved text in the editor"
                            (str "([id, value]) => { const e = (" editor-js ")(); return !!e && e.id === id && e.value === value; }")
                            [id saved])
    (util/move-cursor-to-end)
    (let [{:strs [sent]} (replies)]
      (when hold? (hold!))
      (util/press-seq typed {:delay 10})
      [id sent])))

(def ^:private sentinel "e2e sentinel: copied before the block ref")

(defn- copy-writes-ref-before-late-reply!
  "Edits a block, then copies a ref to it with `copy!` right after the
  typing, the db worker's replies held. Checks that the clipboard holds the
  ref, not the sentinel there before, while the reply to the block's save
  is still held. Then lets the reply through, and checks the block's text
  is saved and what `pasted-shows!` pastes in another block shows it."
  [copy! pasted-shows!]
  (set-clipboard! sentinel)
  (let [saved "copied block"
        text "copied block edited"
        [id sent-before] (edit-unsaved! saved " edited" :hold? true)
        block-ref (str "[[" id "]]")]
    (copy!)
    (let [holds? (clipboard-holds? (format "the clipboard holds %s while the save's reply is held" block-ref) block-ref)
          {:strs [sent delivered]} (replies)]
      (is holds? (format "the clipboard holds the ref %s while the save's reply is held (it reads %s)"
                         block-ref (pr-str (clipboard-text))))
      (is (> sent sent-before) "the block's save was sent to the db worker")
      (is (< delivered sent) "the worker's reply to the save isn't delivered yet when the clipboard holds the ref"))
    (release!)
    (wait-for-quiet!)
    (is (= block-ref (clipboard-text)) "the clipboard still holds the ref once the reply is in")
    (is (= text (db-title id)) "the block's text saved, under the uuid the ref holds")
    (is (= text (pasted-shows! id block-ref)) "pasted in another block, the copy shows the copied block")))

(deftest copy-shortcut-writes-the-ref-while-the-save-reply-is-held
  (testing "Ctrl/Cmd+C in the editor, no text selected, right after typing"
    (copy-writes-ref-before-late-reply! b/copy ref-shows!)))

(deftest copy-embed-shortcut-writes-the-ref-while-the-save-reply-is-held
  (testing "Ctrl/Cmd+Shift+E in the editor, right after typing"
    (copy-writes-ref-before-late-reply! #(k/press "ControlOrMeta+Shift+e" {:delay 100}) embed-shows!)))

(deftest context-menu-copy-block-ref-writes-the-ref-while-the-save-reply-is-held
  ;; the editor is left, its save sent, on the mousedown before the item's
  ;; click: the copy has no save of its own to wait for
  (testing "\"Copy block ref\" in the bullet's menu, right after typing"
    (copy-writes-ref-before-late-reply!
     (fn []
       (let [{:strs [id]} (util/page-value "the editor" editor-js nil)]
         (util/right-click (format ".ls-block[blockid=\"%s\"] .bullet-container .bullet" id))
         (w/click (loc/filter "div[role='menuitem']" :has-text "Copy block ref"))))
     ref-shows!)))

(deftest copy-shortcut-with-the-reply-on-time
  (testing "Ctrl/Cmd+C in the editor, no text selected, the worker's reply not held"
    (set-clipboard! sentinel)
    (let [[id _] (edit-unsaved! "copied block" " edited")
          block-ref (str "[[" id "]]")]
      (b/copy)
      (is (clipboard-holds? (format "the clipboard holds %s" block-ref) block-ref)
          (format "the clipboard holds the ref %s" block-ref))
      (wait-for-quiet!)
      (is (= "copied block edited" (db-title id)) "the copy saved the block's text")
      (is (= "copied block edited" (ref-shows! id block-ref)) "the ref, pasted in another block, shows the copied block"))))
