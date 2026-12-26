(ns logseq.e2e.new-block-save-reply-basic-test
  "Enter saves the block being edited and inserts a new block after it, in
  one transaction. The db worker's broadcast of that transaction puts the new
  block in the UI's db, and the app edits the new block then. The worker's
  reply to the save comes after that, and it's late when the worker is busy.
  A menu the user opened in the new block meanwhile (\"#\" for tags, \"/\"
  for commands) stays open when that reply comes. The app tidies up after
  the save only while its editor is still on the block Enter was pressed in.
  These tests hold the worker's replies to outliner ops, as a busy worker
  would be late with them, so the window stays open for as long as the test
  needs."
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
  `wait-for-quiet!`."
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
  (pw-page/reload-and-wait-app-ready! "new-block-save-reply: worker replies that can be held")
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
  "The editor's block id, its text, and whether it has the focus, or null
  while there's no editor."
  "() => {
     const e = document.querySelector('.editor-wrapper textarea');
     return e && e.id.startsWith('edit-block-')
       ? { id: e.id.slice('edit-block-'.length), value: e.value, focused: document.activeElement === e }
       : null;
   }")

(def ^:private menu-js
  "Whether the editor's menu `ref` (`data-editor-popup-ref`) is open, and the
  names of the menus open."
  "(ref) => {
     const open = Array.from(document.querySelectorAll('[data-editor-popup-ref]'))
       .filter((e) => e.getAttribute('data-state') !== 'closed')
       .map((e) => e.getAttribute('data-editor-popup-ref'));
     return { open: open.includes(ref), menus: open };
   }")

(defn- replies
  "What the app sent the db worker to apply outliner ops, and the replies
  delivered to it."
  []
  (util/page-value "outliner ops sent and answered"
                   "() => { const s = window.__e2eReplies;
                            return { sent: s.sent, delivered: s.delivered, held: s.held.length }; }"
                   nil))

(defn- wait-for-quiet!
  "Waits until every outliner op the app sent has its reply, every request
  the app sent a worker since the held replies were let through has its
  reply, and three animation frames have passed with no message to or from
  a worker. Whatever the app does once Enter's save is answered (one round
  trip to the db worker at most, then a frame to render) is done by then."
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

(defn- enter!
  "Presses Enter, the caret at the end of the block being edited, and waits
  until the app edits the new block. With `hold?`, the db worker's reply to
  Enter's save is held: then this also checks that the save was sent and is
  not answered yet. Returns the new block's id."
  [saved-id & {:keys [hold?]}]
  (let [{:strs [sent]} (replies)]
    ;; `wait-for-quiet!` waits for the replies to what's sent from here on;
    ;; and with `hold?`, the replies to outliner ops are held
    (util/page-value "mark what's sent from here on, and hold the db worker's replies if asked"
                     "(hold) => { const s = window.__e2eReplies; s.mark = s.seq; if (hold) s.hold = true; }"
                     (boolean hold?))
    (util/move-cursor-to-end)
    (util/wait-for-page-fn! "the caret at the end of the block's text"
                            "() => { const e = document.querySelector('.editor-wrapper textarea');
                                     return !!e && e.selectionStart === e.value.length && e.selectionEnd === e.value.length; }"
                            nil)
    (k/enter)
    (b/wait-editor-left saved-id "Enter")
    (let [new-id (b/editing-block-id)]
      (util/wait-for-page-fn! "the new block's editor, empty and focused"
                              (str "(id) => { const e = (" editor-js ")();
                                              return !!e && e.id === id && e.value === '' && e.focused; }")
                              new-id)
      (when hold?
        (let [{:strs [delivered] sent' "sent"} (replies)]
          (is (> sent' sent) "Enter's save was sent to the db worker")
          (is (< delivered sent') "the worker's reply to Enter's save isn't delivered yet")))
      new-id)))

(defn- menu-stays-open-after-late-reply!
  "Presses Enter at the end of a block with the db worker's reply to its save
  held, types `trigger` into the new block, and waits for the editor's menu
  `menu` (its `data-editor-popup-ref`) to open. Then it lets the reply
  through, waits until the app is quiet, and checks that the menu is still
  open in the new block's editor."
  [trigger menu]
  (let [saved-text (str "saved before Enter, then the " menu " menu")]
    (b/new-block saved-text)
    (let [saved-id (b/editing-block-id)
          new-id (enter! saved-id :hold? true)]
      (util/press-seq trigger {:delay 20})
      (util/wait-for-page-fn! (format "the %s menu open in the new block" menu)
                              (str "(ref) => (" menu-js ")(ref).open")
                              menu)
      (let [{:strs [sent delivered]} (replies)]
        (is (< delivered sent) "the worker's reply to Enter's save isn't delivered yet while the menu is open"))
      (util/page-value "release the held replies"
                       "() => { setTimeout(() => window.__e2eReplies.release(), 0); }" nil)
      (wait-for-quiet!)
      (let [{:strs [open menus]} (util/page-value "the editor's menus" menu-js menu)]
        (is open (format "the %s menu is still open once the late reply is in (menus open: %s)"
                         menu (pr-str menus))))
      (is (= {"id" new-id "value" trigger "focused" true}
             (util/page-value "the editor" editor-js nil))
          "the new block is still edited, its text what was typed")
      (is (= saved-text (db-title saved-id)) "Enter saved the block it was pressed in")
      ;; close the menu, then leave the editor
      (k/esc)
      (util/wait-for-page-fn! (format "the %s menu closed" menu)
                              (str "(ref) => !(" menu-js ")(ref).open")
                              menu)
      (util/exit-edit))))

(deftest tag-menu-opened-in-the-new-block-stays-open-when-the-save-reply-is-late
  (testing "Enter, then \"#\" in the new block before the worker's reply to the save"
    (menu-stays-open-after-late-reply! "#" "page-search-hashtag")))

(deftest command-menu-opened-in-the-new-block-stays-open-when-the-save-reply-is-late
  (testing "Enter, then \"/\" in the new block before the worker's reply to the save"
    (menu-stays-open-after-late-reply! "/" "commands")))

(defn- command-menu-items
  "The names of the items the open command menu lists."
  []
  (util/page-value "the command menu's items"
                   "() => Array.from(document.querySelectorAll('[data-editor-popup-ref=\"commands\"] a.menu-link'))
                            .map((a) => a.textContent.trim())"
                   nil))

(deftest enter-without-fast-typing-leaves-a-clean-new-block
  (testing "Enter, nothing typed until the worker's reply to the save: the new block is clean"
    (b/new-block "")
    (let [saved-id (b/editing-block-id)]
      ;; the command menu, opened and filtered in the block Enter is pressed in,
      ;; then closed, its text deleted
      (util/press-seq "/" {:delay 20})
      (util/wait-for-page-fn! "the commands menu open" (str "(ref) => (" menu-js ")(ref).open") "commands")
      (let [all-items (count (command-menu-items))]
        (util/press-seq "todo" {:delay 20})
        (util/wait-for-page-fn! "the commands menu filtered"
                                "(n) => { const items = document.querySelectorAll('[data-editor-popup-ref=\"commands\"] a.menu-link');
                                          return items.length > 0 && items.length < n; }"
                                all-items)
        (doseq [_ (range (count "/todo"))] (k/backspace))
        (util/wait-for-page-fn! "the commands menu closed, the block's text deleted"
                                (str "({ref, id}) => { const e = (" editor-js ")();
                                                       return !(" menu-js ")(ref).open && !!e && e.id === id && e.value === ''; }")
                                {"ref" "commands" "id" saved-id})
        (util/press-seq "saved before Enter" {:delay 20})
        (util/wait-for-page-fn! "the block's text typed"
                                (str "(id) => { const e = (" editor-js ")();
                                                return !!e && e.id === id && e.value === 'saved before Enter'; }")
                                saved-id)
        (let [new-id (enter! saved-id)]
          (wait-for-quiet!)
          (is (= {"id" new-id "value" "" "focused" true}
                 (util/page-value "the editor" editor-js nil))
              "the new block is edited, empty")
          (is (= [] (get (util/page-value "the editor's menus" menu-js "commands") "menus"))
              "no menu open in the new block")
          (is (= "saved before Enter" (db-title saved-id)) "Enter saved the block it was pressed in")
          (is (= "" (db-title new-id)) "the new block's text is empty")
          ;; the command menu in the new block lists every command, not the
          ;; ones filtered in the block before
          (util/press-seq "/" {:delay 20})
          (util/wait-for-page-fn! "the commands menu open in the new block"
                                  (str "(ref) => (" menu-js ")(ref).open") "commands")
          (is (= all-items (count (command-menu-items)))
              "the command menu in the new block isn't the one filtered in the block before")
          (k/esc)
          (util/wait-for-page-fn! "the commands menu closed" (str "(ref) => !(" menu-js ")(ref).open") "commands")
          (util/exit-edit))))))
