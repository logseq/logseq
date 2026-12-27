(ns logseq.e2e.popup-ime-save-reply-basic-test
  "Shift+Up on the first line of the block being edited saves the block,
  then, once that save has landed, leaves the editor and selects the block;
  text typed while the save was on its way is saved first. The editor
  doesn't save text in an IME composition still in progress, nor while a
  menu (\"#\" for tags, \"/\" for commands) is open, where what's typed is
  the menu's: leaving then would lose it. The editor leaves once the
  composition has ended, or the menu closed, and saves the text first.
  These tests hold the db worker's replies to outliner ops, as a busy worker
  would be late with them, type into a menu or an IME composition after the
  key, then let the replies through. The IME is Chromium's own, driven
  over the DevTools protocol (`Input.imeSetComposition`, then
  `Input.insertText` to commit), so the browser fires the composition
  events and puts the text in the editor as a real IME does."
  (:require [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.playwright-page :as pw-page]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import (com.google.gson JsonObject)))

(def ^:private hold-replies-js
  "Init script: counts the app's requests to the db worker to apply outliner
  ops, and their replies. It holds those replies, in order, while
  `window.__e2eReplies.hold` is true, until `release()`. Every other message
  goes through, including the worker's broadcast of a transaction, which
  puts it in the UI's db and comes before its reply. It also notes every
  message to and from a worker by animation frame (`frame`, `busy`), and
  every request still waiting for its reply (`pending`, numbered), for
  `wait-for-quiet!`. (As in `select-block-save-reply-basic-test`.) And it
  notes whether an IME composition is in progress in the page
  (`composing`)."
  "(() => {
     const s = window.__e2eReplies = { hold: false, sent: 0, delivered: 0, held: [],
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
     window.addEventListener('compositionstart', () => { s.composing = true; }, true);
     window.addEventListener('compositionend', () => { s.composing = false; }, true);
   })();")

(defn- with-held-replies
  [f]
  (.addInitScript (w/get-page) hold-replies-js)
  (pw-page/reload-and-wait-app-ready! "popup-ime-save-reply: worker replies that can be held")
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

(def ^:private state-js
  "The block the editor is on, its text, the editor's menus open
  (`data-editor-popup-ref`), the ids of the selected blocks in the order
  they show (not counting those inside another selected block), and
  whether an IME composition is in progress."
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
              menus,
              selected: [...new Set(selected)],
              composing: window.__e2eReplies.composing };
   }")

(defn- ui-state
  []
  (util/page-value "the editor, its menus and the selected blocks" state-js nil))

(defn- selection-is?
  "Waits, for `timeout-ms` at most, until no editor is open and the blocks
  selected are `ids`, in that order. Returns whether they are."
  [what ids & {:keys [timeout-ms] :or {timeout-ms 10000}}]
  (util/wait-for-page-fn what
                         (str "(ids) => { const s = (" state-js ")();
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

(defn- shift-up-held!
  "Edits block `id`, its saved text `saved`, puts the caret at its end, and
  types `typed` there, the db worker's replies to outliner ops held from
  before the typing; then presses Shift+Up, which waits for the block's
  save to select it. Returns the outliner ops sent before the typing."
  [id saved typed]
  (w/click (format ".ls-block[blockid=\"%s\"] .block-content" id))
  (util/wait-for-page-fn! "the block edited, its saved text in the editor"
                          "([id, value]) => { const e = document.querySelector('.editor-wrapper textarea');
                                              return !!e && e.id === 'edit-block-' + id && e.value === value; }"
                          [id saved])
  (util/move-cursor-to-end)
  (let [{:strs [sent]} (replies)]
    (mark! true)
    (util/press-seq typed {:delay 10})
    (k/press "Shift+ArrowUp" {:delay 20})
    (frames! 3)
    (let [{:strs [delivered] sent' "sent"} (replies)]
      (is (> sent' sent) "the block's save was sent to the db worker")
      (is (< delivered sent') "the worker's reply to the save isn't delivered yet after Shift+Up"))
    (is (= {"editor" id "selected" []} (select-keys (ui-state) ["editor" "selected"]))
        "while the save's reply is held, the block is still edited and nothing is selected yet")
    sent))

(defn- menu-open!
  "Waits until the editor's menu `menu` (its `data-editor-popup-ref`) is
  open."
  [menu]
  (util/wait-for-page-fn! (format "the %s menu open" menu)
                          (str "(menu) => (" state-js ")().menus.includes(menu)")
                          menu))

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

(defn- ime-commit!
  "The IME commits `text`: the composition ends."
  [cdp text]
  (.send cdp "Input.insertText" (doto (JsonObject.) (.addProperty "text" ^String text))))

(defn- ui-is?
  "Waits until the editor, its menus, the blocks selected and the
  composition (the keys of `want` in `state-js`'s) are `want`. Returns
  whether they are."
  [what want]
  (util/wait-for-page-fn what
                         (str "(want) => { const s = (" state-js ")();
                                           return Object.keys(want).every((k) => JSON.stringify(s[k]) === JSON.stringify(want[k])); }")
                         want))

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

(defn- reply-in-while-the-editor-waits!
  "Lets the held replies through and waits until the app is quiet. The
  editor, on block `id`, is still open with its text `value` and the menus
  `menus` open, nothing selected; `composing`, whether an IME composition
  is in progress. Nothing is saved meanwhile: the block's text is still
  `saved`, what the held save had."
  [id value menus composing saved]
  (release!)
  (wait-for-quiet!)
  (frames! 10)
  (let [want {"editor" id "value" value "menus" menus "selected" [] "composing" composing}]
    (is (ui-is? "the editor still open, its text and menus as they were" want)
        (format "once the reply is in, the editor is still open with all the text typed, nothing selected (%s)"
                (pr-str (ui-state)))))
  (is (= saved (db-title id)) "nothing saved meanwhile"))

(deftest text-typed-in-the-tag-menu-after-shift-up-is-saved-once-the-menu-closes
  ;; Shift+Up, its save's reply held; typing, then "#ta", which opens the tag
  ;; menu; the reply let through, the menu still open
  (testing "Shift+Up, typing and \"#ta\" before the reply, then Esc"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (shift-up-held! b "beta" " edited")
      (util/press-seq "fresh #ta" {:delay 10})
      (menu-open! "page-search-hashtag")
      (reply-in-while-the-editor-waits! b "beta editedfresh #ta" ["page-search-hashtag"] false "beta edited")
      ;; the menu is as usable as before
      (util/press-seq "s" {:delay 10})
      (is (ui-is? "the menu filtered, still open" {"editor" b "value" "beta editedfresh #tas" "menus" ["page-search-hashtag"]})
          (format "typing goes on in the menu (%s)" (pr-str (ui-state))))
      ;; Esc closes the menu, its text left as typed
      (k/esc)
      (is (selection-is? (format "once the menu is closed, block %s selected, no editor" b) [b])
          (format "once the menu is closed, Shift+Up selects the block (%s)" (pr-str (ui-state))))
      (wait-for-quiet!)
      (frames! 10)
      (is (= {"editor" nil "menus" [] "selected" [b]} (select-keys (ui-state) ["editor" "menus" "selected"]))
          "the selection stays")
      (is (= "beta editedfresh #tas" (db-title b)) "every character typed is saved, the menu's as typed"))))

(deftest text-typed-in-the-command-menu-after-shift-up-is-saved-once-the-menu-closes
  (testing "Shift+Up, typing and \"/hea\" before the reply, then Esc"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (shift-up-held! b "beta" " edited")
      (util/press-seq "fresh /hea" {:delay 10})
      (menu-open! "commands")
      (reply-in-while-the-editor-waits! b "beta editedfresh /hea" ["commands"] false "beta edited")
      (k/esc)
      (is (selection-is? (format "once the menu is closed, block %s selected, no editor" b) [b])
          (format "once the menu is closed, Shift+Up selects the block (%s)" (pr-str (ui-state))))
      (wait-for-quiet!)
      (frames! 10)
      (is (= {"editor" nil "menus" [] "selected" [b]} (select-keys (ui-state) ["editor" "menus" "selected"]))
          "the selection stays")
      (is (= "beta editedfresh /hea" (db-title b)) "every character typed is saved, the menu's as typed"))))

(defn- choose-in-menu!
  "Moves the menu `menu`'s highlight down to its item `item`, and presses
  Enter."
  [menu item]
  (let [chosen-js (format "() => document.querySelector('[data-editor-popup-ref=\"%s\"] .menu-link.chosen')?.innerText ?? null" menu)]
    (loop [n 0]
      (let [chosen (util/page-value "the menu's item highlighted" chosen-js nil)]
        (cond
          (= item chosen) (k/enter)
          (> n 20) (throw (ex-info (format "no item %s in the %s menu" item menu) {:chosen chosen}))
          :else (do (k/press "ArrowDown" {:delay 20})
                    (frames! 2)
                    (recur (inc n))))))))

(deftest a-tag-chosen-in-the-menu-after-shift-up-is-saved
  ;; the menu's choice puts its text in once its own promises are done: the
  ;; block is saved and selected after that, not with the menu's "#ask"
  (testing "Shift+Up, typing and \"#ask\" before the reply, then the tag Task chosen in the menu"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (shift-up-held! b "beta" " edited")
      (util/press-seq "fresh #ask" {:delay 10})
      (menu-open! "page-search-hashtag")
      (reply-in-while-the-editor-waits! b "beta editedfresh #ask" ["page-search-hashtag"] false "beta edited")
      (choose-in-menu! "page-search-hashtag" "Task")
      (is (selection-is? (format "once the tag is chosen, block %s selected, no editor" b) [b])
          (format "once the tag is chosen, Shift+Up selects the block (%s)" (pr-str (ui-state))))
      (wait-for-quiet!)
      (frames! 10)
      (is (= "beta editedfresh" (db-title b)) "the text typed is saved, the menu's \"#ask\" taken out by the choice")
      (let [task (api-value "the tag Task" "() => window.logseq.api.get_page('task')" nil)
            block (api-value "the block" "(id) => window.logseq.api.get_block(id)" b)]
        (is (some #(= (get task "id") (get % "id")) (get block "tags"))
            (format "the block has the tag chosen (tags: %s)" (pr-str (get block "tags")))))
      (is (nil? (api-value "a page \"ask\"" "() => window.logseq.api.get_page('ask')" nil))
          "no page \"ask\": the menu's text wasn't saved before the choice"))))

(deftest text-in-an-ime-composition-after-shift-up-is-saved-once-committed
  ;; Shift+Up, its save's reply held; typing, then an IME composition; the
  ;; reply let through mid-composition
  (testing "Shift+Up, typing and an IME composition before the reply, committed after it"
    (let [[_a b] (blocks! ["alpha" "beta"])
          cdp (cdp-session)]
      (try
        (shift-up-held! b "beta" " edited")
        (util/press-seq "fresh" {:delay 10})
        (ime-compose! cdp "n")
        (ime-compose! cdp "ni")
        (util/wait-for-page-fn! "the composition in the editor"
                                (str "() => { const s = (" state-js ")(); return s.composing && s.value === 'beta editedfreshni'; }")
                                nil)
        (reply-in-while-the-editor-waits! b "beta editedfreshni" [] true "beta edited")
        ;; the composition goes on for a while
        (ime-compose! cdp "nih")
        (ime-compose! cdp "nihao")
        (Thread/sleep 2000)
        (frames! 10)
        (is (= {"editor" b "value" "beta editedfreshnihao" "selected" [] "composing" true}
               (select-keys (ui-state) ["editor" "value" "selected" "composing"]))
            "the composition goes on, the editor open")
        (is (= "beta edited" (db-title b)) "nothing saved mid-composition")
        (ime-commit! cdp "你好")
        (is (selection-is? (format "once the composition is committed, block %s selected, no editor" b) [b])
            (format "once the composition is committed, Shift+Up selects the block (%s)" (pr-str (ui-state))))
        (wait-for-quiet!)
        (frames! 10)
        (is (= {"editor" nil "selected" [b]} (select-keys (ui-state) ["editor" "selected"])) "the selection stays")
        (is (= "beta editedfresh你好" (db-title b)) "the text typed and the text committed are saved")
        (finally
          (.detach cdp))))))

(deftest a-menu-left-open-while-the-key-waits-holds-nothing
  ;; the menu stays open; the user goes on in another block instead: the
  ;; text is saved, and nothing waits on the edit left
  (testing "Shift+Up, typing and \"#ta\" before the reply; after it, the menu left open, a click into another block"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (shift-up-held! b "beta" " edited")
      (util/press-seq "fresh #ta" {:delay 10})
      (menu-open! "page-search-hashtag")
      (reply-in-while-the-editor-waits! b "beta editedfresh #ta" ["page-search-hashtag"] false "beta edited")
      (Thread/sleep 2000)
      (frames! 10)
      (is (= {"editor" b "value" "beta editedfresh #ta" "menus" ["page-search-hashtag"] "selected" []}
             (select-keys (ui-state) ["editor" "value" "menus" "selected"]))
          "the menu left open: the editor stays, nothing lost, nothing selected")
      (w/click (format ".ls-block[blockid=\"%s\"] .block-content" a))
      (is (ui-is? "the other block edited, no menu, nothing selected" {"editor" a "menus" [] "selected" []})
          (format "the click edits the other block (%s)" (pr-str (ui-state))))
      (wait-for-quiet!)
      (frames! 10)
      (is (= {"editor" a "menus" [] "selected" []} (select-keys (ui-state) ["editor" "menus" "selected"]))
          "the key, for the edit left, doesn't select anything later")
      (is (= "beta editedfresh #ta" (db-title b)) "the text typed is saved")
      ;; nothing held: Shift+Up in the other block selects it at once
      (util/move-cursor-to-start)
      (k/press "Shift+ArrowUp" {:delay 20})
      (is (selection-is? (format "block %s selected, no editor" a) [a])
          (format "Shift+Up in the other block selects it (%s)" (pr-str (ui-state))))
      (is (= "alpha" (db-title a)) "the other block's text unchanged"))))
