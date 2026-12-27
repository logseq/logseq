(ns logseq.e2e.leave-edit-save-reply-basic-test
  "Leaving the editor saves the block being edited, then, once that save has
  landed, leaves: Esc (selecting the block), a click outside the editor,
  ArrowUp or ArrowDown across to the block above or below, following the
  link at the caret (Ctrl+O) and zooming in or out (Alt+ArrowRight,
  Alt+ArrowLeft). While the save is on its way the editor is still open,
  and what's typed there meanwhile is saved too before it's left. The
  editor doesn't save text in an IME composition still in progress, nor
  while a menu (\"#\" for tags, \"/\" for commands) is open, where what's
  typed is the menu's: it leaves once the composition has ended, or the
  menu closed, and saves the text first.
  These tests hold the db worker's replies to outliner ops, as a busy worker
  would be late with them, take one of those ways out right after typing,
  type again, then let the replies through: before the editor would save
  that typing on its own (450 ms after the last key). The IME is
  Chromium's own, driven over the DevTools protocol, as in
  `popup-ime-save-reply-basic-test`."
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
  `wait-for-quiet!`, and whether an IME composition is in progress in the
  page (`composing`). (As in `popup-ime-save-reply-basic-test`.)"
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
  (pw-page/reload-and-wait-app-ready! "leave-edit-save-reply: worker replies that can be held")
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
  they show (not counting those inside another selected block), whether an
  IME composition is in progress, and the location's hash."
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
              composing: window.__e2eReplies.composing,
              hash: window.location.hash };
   }")

(defn- ui-state
  []
  (util/page-value "the editor, its menus, the selected blocks and the location" state-js nil))

(defn- ui-is?
  "Waits until the editor, its menus, the blocks selected and the
  composition (the keys of `want` in `state-js`'s) are `want`. Returns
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

(defn- db-title
  "The block's title in the UI's db, its page refs by name."
  [id]
  (get (api-value "the block" "(id) => window.logseq.api.get_block(id)" id) "title"))

(defn- page-exists?
  [page-name]
  (some? (api-value (format "the page %s" page-name) "(name) => window.logseq.api.get_page(name)" page-name)))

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

(defn- leave-held!
  "Edits block `id`, its saved text `saved`, and types `typed` at its end,
  the db worker's replies to outliner ops held from before the typing;
  then leaves the editor with `leave!`, which saves the block and waits for
  that save to leave. Checks that the save was sent, its reply not in yet,
  and the editor still on the block with the text typed."
  [id saved typed leave!]
  (edit-at-end! id saved)
  (let [{:strs [sent]} (replies)]
    (mark! true)
    (util/press-seq typed {:delay 10})
    (leave!)
    (frames! 3)
    (let [{:strs [delivered] sent' "sent"} (replies)]
      (is (> sent' sent) "the block's save was sent to the db worker")
      (is (< delivered sent') "the worker's reply to the save isn't delivered yet"))
    (is (= {"editor" id "value" (str saved typed)} (select-keys (ui-state) ["editor" "value"]))
        "while the save's reply is held, the editor is still on the block, its text as typed")))

(defn- type-then-release!
  "Types `more` in the editor, still open while the save's reply is held,
  and lets the replies through right away, before the editor would save
  that typing on its own; waits until the app is quiet."
  [more]
  (util/press-seq more {:delay 10})
  (release!)
  (wait-for-quiet!)
  (frames! 10)
  (wait-for-quiet!))

;; ---------------------------------------------------------------------------
;; Each way out, text typed while its save is on its way

(deftest esc-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "Esc, then typing, before the save's reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (leave-held! b "beta" " edited" k/esc)
      (type-then-release! "fresh")
      (is (ui-is? (format "no editor, block %s selected" b) {"editor" nil "selected" [b]})
          (format "Esc leaves the editor and selects the block (%s)" (pr-str (ui-state))))
      (is (= "beta editedfresh" (db-title b)) "the text saved and the text typed meanwhile are both saved"))))

(def ^:private outside-point-js
  "A point in the main content, below the page's blocks, where a click is
  outside any block and its editor."
  "() => { const r = document.querySelector('#main-content-container').getBoundingClientRect();
           const x = r.left + r.width - 24, y = r.top + r.height - 24;
           const at = document.elementFromPoint(x, y);
           return { x, y, inBlock: !!(at && at.closest('.ls-block, .block-add-button, textarea, input, button, a')) }; }")

(defn- click-outside!
  []
  (let [{:strs [x y inBlock]} (util/page-value "a point outside the blocks" outside-point-js nil)]
    (is (not inBlock) "the point clicked is outside any block")
    (.click (.mouse (w/get-page)) (double x) (double y))))

(defn- back-into-editor!
  "Puts the caret back at the end of the editor's text, as a click into the
  editor, still open, does, for typing there."
  [id]
  (w/click (format "#edit-block-%s" id))
  (util/move-cursor-to-end))

(deftest outside-click-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "a click outside the editor, back into it and typing, before the save's reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (leave-held! b "beta" " edited" click-outside!)
      (back-into-editor! b)
      (type-then-release! "fresh")
      (is (ui-is? "no editor, nothing selected" {"editor" nil "selected" []})
          (format "the click outside leaves the editor (%s)" (pr-str (ui-state))))
      (is (= "beta editedfresh" (db-title b)) "the text saved and the text typed meanwhile are both saved"))))

(deftest arrow-up-across-blocks-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "ArrowUp on the first line, then typing, before the save's reply"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (leave-held! b "beta" " edited" k/arrow-up)
      (type-then-release! "fresh")
      (is (ui-is? (format "the editor on block %s above, its text" a) {"editor" a "value" "alpha" "selected" []})
          (format "ArrowUp moves to the block above (%s)" (pr-str (ui-state))))
      (is (= "beta editedfresh" (db-title b)) "the text saved and the text typed meanwhile are both saved")
      (is (= "alpha" (db-title a)) "the block moved to is as it was"))))

(deftest arrow-down-across-blocks-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "ArrowDown on the last line, then typing, before the save's reply"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (leave-held! a "alpha" " edited" k/arrow-down)
      (type-then-release! "fresh")
      (is (ui-is? (format "the editor on block %s below, its text" b) {"editor" b "value" "beta" "selected" []})
          (format "ArrowDown moves to the block below (%s)" (pr-str (ui-state))))
      (is (= "alpha editedfresh" (db-title a)) "the text saved and the text typed meanwhile are both saved")
      (is (= "beta" (db-title b)) "the block moved to is as it was"))))

(deftest follow-link-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "Ctrl+O on a page ref, then typing, before the save's reply"
    (let [[_a b] (blocks! ["alpha" "[[gamma]] beta"])]
      (is (page-exists? "gamma") "the page linked to")
      (leave-held! b "[[gamma]] beta" " edited" #(k/press "ControlOrMeta+o"))
      (type-then-release! "fresh")
      (is (ui-is? "no editor, the page linked to open" {"editor" nil})
          (format "Ctrl+O leaves the editor (%s)" (pr-str (ui-state))))
      (is (util/wait-for-page-fn "the page linked to open"
                                 "() => (document.querySelector('.ls-page-title')?.innerText ?? '').toLowerCase().includes('gamma')"
                                 nil)
          (format "the page linked to is open (%s)" (pr-str (ui-state))))
      (is (= "[[gamma]] beta editedfresh" (db-title b)) "the text saved and the text typed meanwhile are both saved"))))

(defn- zoom-in! [] (k/press (if util/mac? "Meta+." "Alt+ArrowRight")))
(defn- zoom-out! [] (k/press (if util/mac? "Meta+," "Alt+ArrowLeft")))

(defn- zoomed-in?
  "Waits until the location names block `id`, zoomed in on, or, with
  `out?`, no longer does. Returns whether it does."
  [id & {:keys [out?]}]
  (util/wait-for-page-fn (format "zoomed %s: the location %s block %s" (if out? "out" "in") (if out? "no longer names" "names") id)
                         "([id, out]) => window.location.hash.includes(id) !== out"
                         [id (boolean out?)]))

;; Zooming in or out, the editor shows the block again where it's zoomed
;; to, with all the text typed: the text typed while the save was on its
;; way is in the editor still. It's in the db, though, only if the zoom
;; saved it: the editor would save it on its own 450 ms after the last key,
;; but not in a block with a tag, as these have, so what's in the db is
;; what the zoom saved.

(deftest zoom-in-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "zooming in on the block, then typing, before the save's reply"
    (let [[_a b] (blocks! ["alpha" "beta #zin"])]
      (leave-held! b "beta #zin" " edited" zoom-in!)
      (type-then-release! "fresh")
      (is (zoomed-in? b) (format "zoomed in on the block (%s)" (pr-str (ui-state))))
      (is (ui-is? "the editor on the block zoomed in on, all the text typed in it"
                  {"editor" b "value" "beta #zin editedfresh"})
          (format "the editor shows the block where it's zoomed to (%s)" (pr-str (ui-state))))
      (is (= "beta #zin editedfresh" (db-title b)) "the text saved and the text typed meanwhile are both saved"))))

(deftest zoom-out-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "zooming out of the block zoomed in on, then typing, before the save's reply"
    (let [[_a b] (blocks! ["alpha" "beta #zout"])]
      (edit-at-end! b "beta #zout")
      (zoom-in!)
      (util/wait-for-page-fn! (str "zoomed in: the location names block " b)
                              "(id) => window.location.hash.includes(id)" b)
      (util/exit-edit)
      (wait-for-quiet!)
      (leave-held! b "beta #zout" " edited" zoom-out!)
      (type-then-release! "fresh")
      (is (zoomed-in? b :out? true) (format "zoomed out of the block (%s)" (pr-str (ui-state))))
      (is (ui-is? "the editor on the block zoomed out of, all the text typed in it"
                  {"editor" b "value" "beta #zout editedfresh"})
          (format "the editor shows the block where it's zoomed to (%s)" (pr-str (ui-state))))
      (is (= "beta #zout editedfresh" (db-title b)) "the text saved and the text typed meanwhile are both saved"))))

;; ---------------------------------------------------------------------------
;; A menu or an IME composition begun while the save is on its way: nothing
;; is saved from it while it lasts (a menu's half-typed "#ask" isn't a tag),
;; and the editor is left once it has ended, its text saved first

(defn- menu-open!
  "Waits until the editor's menu `menu` (its `data-editor-popup-ref`) is
  open."
  [menu]
  (util/wait-for-page-fn! (format "the %s menu open" menu)
                          (str "(menu) => (" state-js ")().menus.includes(menu)")
                          menu))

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

(defn- reply-in-while-the-editor-waits!
  "Lets the held replies through and waits until the app is quiet. The
  editor, on block `id`, is still open with its text `value` and the menus
  `menus` open; `composing`, whether an IME composition is in progress.
  Nothing is saved meanwhile: the block's text is still `saved`, what the
  held save had."
  [id value menus composing saved]
  (release!)
  (wait-for-quiet!)
  (frames! 10)
  (let [want {"editor" id "value" value "menus" menus "selected" [] "composing" composing}]
    (is (ui-is? "the editor still open, its text and menus as they were" want)
        (format "once the reply is in, the editor is still open with all the text typed (%s)"
                (pr-str (ui-state)))))
  (is (= saved (db-title id)) "nothing saved meanwhile"))

(defn- has-tag-task-and-no-page-ask!
  [id]
  (let [task (api-value "the tag Task" "() => window.logseq.api.get_page('task')" nil)
        block (api-value "the block" "(id) => window.logseq.api.get_block(id)" id)]
    (is (some #(= (get task "id") (get % "id")) (get block "tags"))
        (format "the block has the tag chosen (tags: %s)" (pr-str (get block "tags")))))
  (is (not (page-exists? "ask"))
      "no page \"ask\": the menu's text wasn't saved before the choice"))

(deftest esc-then-a-tag-chosen-while-the-save-reply-is-held-saves-the-choice-and-no-stray-tag
  (testing "Esc, then typing and \"#ask\", the reply in with the tag menu open, then the tag Task chosen"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (leave-held! b "beta" " edited" k/esc)
      (util/press-seq "fresh #ask" {:delay 10})
      (menu-open! "page-search-hashtag")
      (reply-in-while-the-editor-waits! b "beta editedfresh #ask" ["page-search-hashtag"] false "beta edited")
      (choose-in-menu! "page-search-hashtag" "Task")
      (is (ui-is? (format "once the tag is chosen, no editor, block %s selected" b) {"editor" nil "selected" [b]})
          (format "once the tag is chosen, Esc leaves the editor and selects the block (%s)" (pr-str (ui-state))))
      (wait-for-quiet!)
      (frames! 10)
      (is (= "beta editedfresh" (db-title b)) "the text typed is saved, the menu's \"#ask\" taken out by the choice")
      (has-tag-task-and-no-page-ask! b))))

(deftest arrow-up-then-a-tag-chosen-while-the-save-reply-is-held-saves-the-choice-and-no-stray-tag
  (testing "ArrowUp, then typing and \"#ask\", the reply in with the tag menu open, then the tag Task chosen"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (leave-held! b "beta" " edited" k/arrow-up)
      (util/press-seq "fresh #ask" {:delay 10})
      (menu-open! "page-search-hashtag")
      (reply-in-while-the-editor-waits! b "beta editedfresh #ask" ["page-search-hashtag"] false "beta edited")
      (choose-in-menu! "page-search-hashtag" "Task")
      (is (ui-is? (format "once the tag is chosen, the editor on block %s above" a) {"editor" a "value" "alpha" "menus" []})
          (format "once the tag is chosen, ArrowUp moves to the block above (%s)" (pr-str (ui-state))))
      (wait-for-quiet!)
      (frames! 10)
      (is (= "beta editedfresh" (db-title b)) "the text typed is saved, the menu's \"#ask\" taken out by the choice")
      (has-tag-task-and-no-page-ask! b))))

(deftest arrow-down-then-a-tag-chosen-while-the-save-reply-is-held-saves-the-choice-and-no-stray-tag
  (testing "ArrowDown, then typing and \"#ask\", the reply in with the tag menu open, then the tag Task chosen"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (leave-held! a "alpha" " edited" k/arrow-down)
      (util/press-seq "fresh #ask" {:delay 10})
      (menu-open! "page-search-hashtag")
      (reply-in-while-the-editor-waits! a "alpha editedfresh #ask" ["page-search-hashtag"] false "alpha edited")
      (choose-in-menu! "page-search-hashtag" "Task")
      (is (ui-is? (format "once the tag is chosen, the editor on block %s below" b) {"editor" b "value" "beta" "menus" []})
          (format "once the tag is chosen, ArrowDown moves to the block below (%s)" (pr-str (ui-state))))
      (wait-for-quiet!)
      (frames! 10)
      (is (= "alpha editedfresh" (db-title a)) "the text typed is saved, the menu's \"#ask\" taken out by the choice")
      (has-tag-task-and-no-page-ask! a))))

(deftest esc-then-a-command-menu-closed-while-the-save-reply-is-held-saves-the-text-as-typed
  ;; Esc on a menu open closes it and leaves the editor, as it does when
  ;; the save is quick
  (testing "Esc, then typing and \"/hea\", the reply in with the command menu open, then Esc"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (leave-held! b "beta" " edited" k/esc)
      (util/press-seq "fresh /hea" {:delay 10})
      (menu-open! "commands")
      (reply-in-while-the-editor-waits! b "beta editedfresh /hea" ["commands"] false "beta edited")
      (k/esc)
      (is (ui-is? (format "once the menu is closed, no editor, block %s selected" b) {"editor" nil "menus" [] "selected" [b]})
          (format "once the menu is closed, the editor is left and the block selected (%s)" (pr-str (ui-state))))
      (wait-for-quiet!)
      (frames! 10)
      (is (= {"editor" nil "menus" [] "selected" [b]} (select-keys (ui-state) ["editor" "menus" "selected"]))
          "the selection stays")
      (is (= "beta editedfresh /hea" (db-title b)) "every character typed is saved, the menu's as typed"))))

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

(defn- composing-held!
  "Types `more` in the editor on block `id`, whose saved text is `saved` and
  whose save's reply is held, then starts an IME composition, lets the
  reply through mid-composition and goes on composing. Checks nothing is
  saved meanwhile, the editor still open; then the IME commits \"你好\"."
  [cdp id saved more]
  (util/press-seq more {:delay 10})
  (ime-compose! cdp "n")
  (ime-compose! cdp "ni")
  (util/wait-for-page-fn! "the composition in the editor"
                          (str "(value) => { const s = (" state-js ")(); return s.composing && s.value === value; }")
                          (str saved more "ni"))
  (reply-in-while-the-editor-waits! id (str saved more "ni") [] true saved)
  ;; the composition goes on for a while
  (ime-compose! cdp "nih")
  (ime-compose! cdp "nihao")
  (Thread/sleep 1000)
  (frames! 10)
  (is (= {"editor" id "value" (str saved more "nihao") "composing" true}
         (select-keys (ui-state) ["editor" "value" "composing"]))
      "the composition goes on, the editor open")
  (is (= saved (db-title id)) "nothing saved mid-composition")
  (ime-commit! cdp "你好"))

(deftest esc-then-an-ime-composition-while-the-save-reply-is-held-saves-it-once-committed
  (testing "Esc, then typing and an IME composition before the reply, committed after it"
    (let [[_a b] (blocks! ["alpha" "beta"])
          cdp (cdp-session)]
      (try
        (leave-held! b "beta" " edited" k/esc)
        (composing-held! cdp b "beta edited" "fresh")
        (is (ui-is? (format "once the composition is committed, no editor, block %s selected" b) {"editor" nil "selected" [b]})
            (format "once the composition is committed, Esc leaves the editor and selects the block (%s)" (pr-str (ui-state))))
        (wait-for-quiet!)
        (frames! 10)
        (is (= "beta editedfresh你好" (db-title b)) "the text typed and the text committed are saved")
        (finally
          (.detach cdp))))))

(deftest arrow-up-then-an-ime-composition-while-the-save-reply-is-held-saves-it-once-committed
  (testing "ArrowUp, then typing and an IME composition before the reply, committed after it"
    (let [[a b] (blocks! ["alpha" "beta"])
          cdp (cdp-session)]
      (try
        (leave-held! b "beta" " edited" k/arrow-up)
        (composing-held! cdp b "beta edited" "fresh")
        (is (ui-is? (format "once the composition is committed, the editor on block %s above" a) {"editor" a "value" "alpha"})
            (format "once the composition is committed, ArrowUp moves to the block above (%s)" (pr-str (ui-state))))
        (wait-for-quiet!)
        (frames! 10)
        (is (= "beta editedfresh你好" (db-title b)) "the text typed and the text committed are saved")
        (finally
          (.detach cdp))))))

(deftest arrow-down-then-an-ime-composition-while-the-save-reply-is-held-saves-it-once-committed
  (testing "ArrowDown, then typing and an IME composition before the reply, committed after it"
    (let [[a b] (blocks! ["alpha" "beta"])
          cdp (cdp-session)]
      (try
        (leave-held! a "alpha" " edited" k/arrow-down)
        (composing-held! cdp a "alpha edited" "fresh")
        (is (ui-is? (format "once the composition is committed, the editor on block %s below" b) {"editor" b "value" "beta"})
            (format "once the composition is committed, ArrowDown moves to the block below (%s)" (pr-str (ui-state))))
        (wait-for-quiet!)
        (frames! 10)
        (is (= "alpha editedfresh你好" (db-title a)) "the text typed and the text committed are saved")
        (finally
          (.detach cdp))))))

(deftest zoom-in-then-an-ime-composition-while-the-save-reply-is-held-saves-it-once-committed
  (testing "zooming in on the block, then typing and an IME composition before the reply, committed after it"
    (let [[_a b] (blocks! ["alpha" "beta"])
          cdp (cdp-session)]
      (try
        (leave-held! b "beta" " edited" zoom-in!)
        (composing-held! cdp b "beta edited" "fresh")
        (is (zoomed-in? b) (format "once the composition is committed, zoomed in on the block (%s)" (pr-str (ui-state))))
        (wait-for-quiet!)
        (frames! 10)
        (is (= "beta editedfresh你好" (db-title b)) "the text typed and the text committed are saved")
        (is (ui-is? "the editor on the block zoomed in on, no composition" {"editor" b "value" "beta editedfresh你好" "composing" false})
            (format "the editor shows the block where it's zoomed to (%s)" (pr-str (ui-state))))
        ;; the editor goes on as ever: Esc leaves it
        (k/esc)
        (is (ui-is? (format "no editor, block %s selected" b) {"editor" nil "selected" [b]})
            (format "Esc leaves the editor (%s)" (pr-str (ui-state))))
        (finally
          (.detach cdp))))))

;; ---------------------------------------------------------------------------
;; Waiting holds nothing

(deftest a-menu-left-open-while-esc-waits-holds-nothing
  ;; the menu stays open; the user goes on in another block instead: the
  ;; text is saved, and nothing waits on the edit left
  (testing "Esc, typing and \"#ta\" before the reply; after it, the menu left open, a click into another block"
    (let [[a b] (blocks! ["alpha" "beta"])]
      (leave-held! b "beta" " edited" k/esc)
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
          "Esc, for the edit left, doesn't leave the other block's editor later")
      (is (= "beta editedfresh #ta" (db-title b)) "the text typed is saved")
      ;; nothing held: Esc in the other block leaves it at once
      (k/esc)
      (is (ui-is? (format "no editor, block %s selected" a) {"editor" nil "selected" [a]})
          (format "Esc in the other block leaves it (%s)" (pr-str (ui-state))))
      (is (= "alpha" (db-title a)) "the other block's text unchanged"))))

