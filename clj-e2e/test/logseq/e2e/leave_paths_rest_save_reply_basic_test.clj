(ns logseq.e2e.leave-paths-rest-save-reply-basic-test
  "Commands that save the block being edited (or insert a block) and, once
  that's in, leave the editor or move it: the query command, a template
  inserted, an embed chosen, a block made the comments area, a command
  that ends by leaving the editor (Advanced query). While that save is on
  its way the editor is still open, and what's typed there meanwhile is
  saved too before the editor is left: none of it is lost, and the
  command still does what it does. The editor doesn't save text while a
  menu (\"#\" for tags) is open, where what's typed is the menu's: it
  leaves once the menu is closed, the text saved first, and no half-typed
  tag is made a page. Some ways out save that text already, and are
  checked here too: /Code block (its last step saves the block again), the
  table's title cell (its popup, closing, saves again) and the quick add
  dialog's \"Add to today\" (a click outside the editor, which saves it).
  These tests hold the db worker's replies to outliner ops, as a busy worker
  would be late with them, run the command, type, then let the replies
  through: before the editor would save that typing on its own (450 ms
  after the last key). (As `leave-edit-save-reply-basic-test` does for Esc
  and the other ways out.)"
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.page :as page]
            [logseq.e2e.playwright-page :as pw-page]
            [logseq.e2e.util :as util]
            [wally.main :as w]))

(def ^:private hold-replies-js
  "Init script: counts the app's requests to the db worker to apply outliner
  ops, and their replies. It holds those replies, in order, while
  `window.__e2eReplies.hold` is true, until `release()`; with `saves` set,
  only those to the requests that save a block's text (`save-block`).
  Every other message goes through, including the worker's broadcast of a
  transaction, which puts it in the UI's db and comes before its reply. It
  also notes every message to and from a worker by animation frame
  (`frame`, `busy`), and every request still waiting for its reply
  (`pending`, numbered), for `wait-for-quiet!`. With `noAutosave` set,
  until `release()`, the editor's own save 450 ms after the last key
  doesn't go (`hold-off-autosave!`). (As in
  `leave-edit-save-reply-basic-test`.)"
  "(() => {
     const s = window.__e2eReplies = { hold: false, saves: false, noAutosave: false, sent: 0, delivered: 0, held: [],
                                       frame: 0, busy: 0, seq: 0, mark: 0, pending: new Map() };
     const setTimeout0 = window.setTimeout;
     window.setTimeout = function (fn, ms, ...rest) {
       if (s.noAutosave && ms === 450 && typeof fn === 'function') return setTimeout0.call(this, () => {}, ms);
       return setTimeout0.call(this, fn, ms, ...rest);
     };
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
     s.release = () => { s.hold = false; s.saves = false; s.noAutosave = false; s.mark = s.seq;
                         for (const deliver of s.held.splice(0)) deliver(); };
   })();")

(defn- with-held-replies
  [f]
  (.addInitScript (w/get-page) hold-replies-js)
  (pw-page/reload-and-wait-app-ready! "leave-paths-rest-save-reply: worker replies that can be held")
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
  "The block the editor is on, its text, the editor's menus open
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
              menus,
              selected: [...new Set(selected)],
              dialog: !!document.querySelector('[role=dialog][data-state=open]') };
   }")

(defn- ui-state
  []
  (util/page-value "the editor, its menus and the selected blocks" state-js nil))

(defn- ui-is?
  "Waits until the editor, its menus and the blocks selected (the keys of
  `want` in `state-js`'s) are `want`. Returns whether they are."
  [what want & {:keys [timeout-ms] :or {timeout-ms 10000}}]
  (util/wait-for-page-fn what
                         (str "(want) => { const s = (" state-js ")();
                                           return Object.keys(want).every((k) => JSON.stringify(s[k]) === JSON.stringify(want[k])); }")
                         want
                         :timeout-ms timeout-ms))

(def ^:private page-block-ids-js
  "The ids of the page's blocks, in the order they show."
  "() => [...document.querySelectorAll('.ls-page-blocks .page-blocks-inner .ls-block[blockid]')].map(b => b.getAttribute('blockid'))")

(defn- mark!
  "Marks what's sent from here on for `wait-for-quiet!`, and holds the db
  worker's replies to outliner ops from here on with `hold`: :all, or
  :saves, those to the saves of a block's text only."
  [hold]
  (util/page-value "mark what's sent from here on, and hold the db worker's replies if asked"
                   "(hold) => { const s = window.__e2eReplies; s.mark = s.seq;
                                if (hold) { s.hold = true; s.saves = hold === 'saves'; } }"
                   (some-> hold name)))

(defn- hold-off-autosave!
  "Until the replies are released, the editor doesn't save on its own
  (450 ms after the last key): a command's steps, slow under load, would
  find the block saved by then, and nothing of their own to save."
  []
  (util/page-value "hold off the editor's own save"
                   "() => { window.__e2eReplies.noAutosave = true; }" nil))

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

(defn- type-then-release!
  "Types `more` in the editor, still open while the reply is held, and lets
  the replies through right away, before the editor would save that typing
  on its own; waits until the app is quiet."
  [more]
  (util/press-seq more {:delay 10})
  (release!)
  (wait-for-quiet!)
  (frames! 10)
  (wait-for-quiet!))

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

(defn- page-exists?
  [page-name]
  (some? (api-value (format "the page %s" page-name) "(name) => window.logseq.api.get_page(name)" page-name)))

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
;; A menu open while the command waits: nothing is saved from it while it
;; lasts (a half-typed "#ask" isn't a tag), and the command goes on once
;; it's closed, the text saved first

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

(defn- tag-typed-then-chosen!
  "Types `more` and \"#ask\" in the editor on block `id`, still open while
  the reply is held, opening the tag menu; lets the reply through, and
  checks the editor waits, still open, its text and the menu as they were,
  `value` and the block's text `saved`; then chooses the tag Task."
  [id value saved more]
  (util/press-seq (str more " #ask") {:delay 10})
  (menu-open! "page-search-hashtag")
  (release!)
  (wait-for-quiet!)
  (frames! 10)
  (is (ui-is? "the editor still open, its text and the tag menu as they were"
              {"editor" id "value" (str value more " #ask") "menus" ["page-search-hashtag"]})
      (format "once the reply is in, the editor is still open with all the text typed (%s)" (pr-str (ui-state))))
  (is (= saved (db-title id)) "nothing saved meanwhile")
  (choose-in-menu! "page-search-hashtag" "Task")
  (wait-for-quiet!)
  (frames! 10)
  (wait-for-quiet!))

(defn- no-stray-tag!
  []
  (is (not (page-exists? "ask"))
      "no page \"ask\": the menu's text wasn't saved before the choice"))

(defn- db-value
  "What the datalog `query`, of block `id`'s uuid (`?u`), finds in the db."
  [what query id]
  (api-value what
             "([q, id]) => window.logseq.api.datascript_query(q, '#uuid \"' + id + '\"')"
             [query id]))

(defn- tags-of
  "Block `id`'s tags, their idents, e.g. \":logseq.class/Task\"."
  [id]
  (set (map first (db-value "the block's tags"
                            "[:find ?i :in $ ?u :where [?b :block/uuid ?u] [?b :block/tags ?t] [?t :db/ident ?i]]"
                            id))))

;; ---------------------------------------------------------------------------
;; /Query: the block's text becomes its query

(def ^:private query-q
  "[:find (pull ?q [:block/title]) . :in $ ?u :where [?b :block/uuid ?u] [?b :logseq.property/query ?q]]")

(defn- query-of
  "Block `id`'s query, its text."
  [id]
  (get (db-value "the block's query" query-q id) "title"))

(defn- query-command-held!
  "Edits block `id`, its saved text `saved`, types `typed` at its end, the
  db worker's replies to outliner ops held from before the typing, and runs
  /Query, which saves the block, then makes its text its query."
  [id saved typed]
  (edit-at-end! id saved)
  (mark! :all)
  (util/press-seq typed {:delay 10})
  (util/input-command "query")
  (held! id (str saved typed " ")))

(deftest query-command-then-typing-while-the-save-reply-is-held-saves-the-text-in-the-query
  (testing "/Query, then typing, before the save's reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (query-command-held! b "beta" " edited")
      (type-then-release! "fresh")
      (is (ui-is? "no editor" {"editor" nil}) (format "the command leaves the editor (%s)" (pr-str (ui-state))))
      (is (contains? (tags-of b) ":logseq.class/Query") "the block is a query")
      (is (= "beta edited fresh" (query-of b)) "the text saved and the text typed meanwhile are both the query's")
      (is (= "" (db-title b)) "the block's text is its query now"))))

(deftest query-command-then-a-tag-chosen-while-the-save-reply-is-held-saves-the-choice-and-no-stray-tag
  (testing "/Query, then typing and \"#ask\", the reply in with the tag menu open, then the tag Task chosen"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (query-command-held! b "beta" " edited")
      (tag-typed-then-chosen! b "beta edited " "beta edited" "fresh")
      (is (ui-is? "once the tag is chosen, no editor" {"editor" nil "menus" []})
          (format "once the tag is chosen, the command leaves the editor (%s)" (pr-str (ui-state))))
      (is (= #{":logseq.class/Query" ":logseq.class/Task"} (tags-of b))
          "the block is a query, and has the tag chosen")
      (is (= "beta edited fresh" (query-of b)) "the text typed is the query's, the menu's \"#ask\" taken out by the choice")
      (no-stray-tag!))))

(deftest query-command-then-typing-then-esc-while-the-save-reply-is-held-saves-the-text-in-the-query
  ;; Esc leaves the editor once its own save is in: the block still becomes
  ;; a query (as before), the text typed meanwhile in it
  (testing "/Query, then typing and Esc, before the saves' replies"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (query-command-held! b "beta" " edited")
      (util/press-seq "fresh" {:delay 10})
      (k/esc)
      (frames! 3)
      (release!)
      (wait-for-quiet!)
      (frames! 10)
      (wait-for-quiet!)
      (is (ui-is? "no editor" {"editor" nil}) (format "Esc leaves the editor (%s)" (pr-str (ui-state))))
      (is (contains? (tags-of b) ":logseq.class/Query") "the block is a query")
      (is (= "beta edited fresh" (query-of b)) "the text saved and the text typed meanwhile are both the query's")
      (is (= "" (db-title b)) "the block's text is its query now"))))

;; ---------------------------------------------------------------------------
;; /Template: the template's blocks inserted, the editor on the last one

(defn- blocks-and-template!
  "Blocks with `titles`, then, after them, a template, \"tmpl\" (tagged
  Template), its blocks \"t one\" and \"t two\", then a block \"end\".
  Returns the ids of the blocks with `titles`, in the order they show, the
  editor left."
  [titles]
  (b/new-blocks (conj (vec titles) "tmpl"))
  (util/set-tag "Template")
  (b/new-blocks ["t one" "t two" "end"])
  ;; both selected from \"t two\", indented under it (as commands-basic-test)
  (k/arrow-up)
  (w/wait-for "textarea:text('t two')")
  (util/repeat-keyboard 2 "Shift+ArrowUp")
  (k/tab)
  (mark! nil)
  (util/exit-edit)
  (wait-for-quiet!)
  (let [ids (util/page-value "the page's blocks" page-block-ids-js nil)]
    (is (= (+ 4 (count titles)) (count ids)) "the page's blocks")
    (vec (take (count titles) ids))))

(def ^:private page-titles-q
  "[:find ?c ?t :in $ ?u :where [?b :block/uuid ?u] [?b :block/page ?p] [?c :block/page ?p] [?c :block/title ?t]]")

(defn- page-titles
  "The text of each block on block `id`'s page."
  [id]
  (map second (db-value "the page's blocks' texts" page-titles-q id)))

(defn- template-held!
  "In the editor, the db worker's replies to outliner ops held, chooses the
  template \"tmpl\" from /Template."
  []
  (mark! :all)
  (util/input-command "template")
  (util/press-seq "tmpl" {:delay 20})
  (w/wait-for "a.menu-link.chosen:has-text('tmpl')")
  (k/enter))

(defn- template-inserted!
  "Checks the template's blocks are inserted once on block `id`'s page, the
  editor on the last one."
  [id]
  (is (ui-is? "the editor on the template's last block" {"value" "t two" "menus" []})
      (format "the editor goes to the template's last block (%s)" (pr-str (ui-state))))
  (let [titles (page-titles id)]
    (is (= 2 (count (filter #{"t two"} titles))) (format "the template's last block inserted once (%s)" (pr-str titles)))
    (is (not= id (get (ui-state) "editor")) "the editor left the block the template was inserted in")))

(deftest template-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "/Template in a block with text, then typing, before the reply"
    (let [[b] (blocks-and-template! ["beta"])]
      (edit-at-end! b "beta")
      (util/press-seq " edited" {:delay 10})
      (template-held!)
      (held! b "beta edited ")
      (type-then-release! "fresh")
      (template-inserted! b)
      (is (= 2 (count (filter #{"t one"} (page-titles b)))) "the template's first block inserted once")
      (is (= "beta edited fresh" (db-title b)) "the text saved and the text typed meanwhile are both saved"))))

(deftest template-in-an-empty-block-then-typing-while-the-reply-is-held-saves-the-text-after-the-template
  ;; the template's first block takes the empty block typed in; the editor
  ;; shows its text once it's in the db, and what's typed goes after it
  (testing "/Template in an empty block, then typing, before the reply"
    (let [[_a b] (blocks-and-template! ["alpha" ""])]
      (edit-at-end! b "")
      (template-held!)
      (held! b "t one")
      (type-then-release! "fresh")
      (template-inserted! b)
      (is (= "t onefresh" (db-title b)) "the template's first block took the empty block, the text typed after it"))))

(deftest template-then-a-tag-chosen-while-the-reply-is-held-saves-the-choice-and-no-stray-tag
  (testing "/Template, then typing and \"#ask\", the reply in with the tag menu open, then the tag Task chosen"
    (let [[b] (blocks-and-template! ["beta"])]
      (edit-at-end! b "beta")
      (util/press-seq " edited" {:delay 10})
      (template-held!)
      (held! b "beta edited ")
      (tag-typed-then-chosen! b "beta edited " "beta edited" "fresh")
      (template-inserted! b)
      (is (= "beta edited fresh" (db-title b)) "the text typed is saved, the menu's \"#ask\" taken out by the choice")
      (is (contains? (tags-of b) ":logseq.class/Task") "the block has the tag chosen")
      (no-stray-tag!))))

;; ---------------------------------------------------------------------------
;; /Advanced query and /Code block: their last step (`:editor/exit`) saves
;; the block, then leaves the editor. /Code block saves the block first,
;; then turns it (`:editor/upsert-type-block`): text typed during that
;; first save is saved by the last step's

(defn- command-held-at-its-save!
  "Edits block `id`, its saved text `saved`, types `typed` at its end, and
  runs `command`, the db worker's replies to the saves of a block's text
  held: the reply the command's save waits for. The editor's own save of
  what's typed held off meanwhile: Advanced query's steps before its last
  one each wait for the worker, which takes a while under load."
  [id saved typed command]
  (edit-at-end! id saved)
  (hold-off-autosave!)
  (util/press-seq typed {:delay 10})
  (mark! :saves)
  (util/input-command command)
  (held! id (str saved typed " ")))

(def ^:private display-type-q
  "[:find ?t . :in $ ?u :where [?b :block/uuid ?u] [?b :logseq.property.node/display-type ?t]]")

(deftest advanced-query-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "/Advanced query, then typing, before its save's reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (command-held-at-its-save! b "beta" " edited" "advanced query")
      (type-then-release! "fresh")
      (is (ui-is? "no editor" {"editor" nil}) (format "the command leaves the editor (%s)" (pr-str (ui-state))))
      (is (contains? (tags-of b) ":logseq.class/Query") "the block is a query")
      (is (= "beta edited fresh" (db-title b)) "the text saved and the text typed meanwhile are both saved"))))

(deftest advanced-query-then-a-tag-chosen-while-the-save-reply-is-held-saves-the-choice-and-no-stray-tag
  (testing "/Advanced query, then typing and \"#ask\", the reply in with the tag menu open, then the tag Task chosen"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (command-held-at-its-save! b "beta" " edited" "advanced query")
      (tag-typed-then-chosen! b "beta edited " "beta edited" "fresh")
      (is (ui-is? "once the tag is chosen, no editor" {"editor" nil "menus" []})
          (format "once the tag is chosen, the command leaves the editor (%s)" (pr-str (ui-state))))
      (is (= "beta edited fresh" (db-title b)) "the text typed is saved, the menu's \"#ask\" taken out by the choice")
      (is (= #{":logseq.class/Query" ":logseq.class/Task"} (tags-of b)) "the block is a query, and has the tag chosen")
      (no-stray-tag!))))

(deftest code-block-then-typing-while-the-save-reply-is-held-saves-the-text
  ;; not exposed: the block is turned once its save is in, and the
  ;; command's last step saves it again (as before)
  (testing "/Code block in a block with text, then typing, before its save's reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (command-held-at-its-save! b "beta" " edited" "code block")
      (type-then-release! "fresh")
      (let [ids (util/page-value "the page's blocks" page-block-ids-js nil)]
        (is (= 3 (count ids)) "a block after it, the code block")
        (is (= b (second ids)))
        (is (= "code" (db-value "the new block's display type" display-type-q (last ids)))
            "the block after it is a code block"))
      (is (= "beta edited fresh" (db-title b)) "the text saved and the text typed meanwhile are both saved"))))

;; ---------------------------------------------------------------------------
;; /Node embed: the embed inserted after the block, the editor on it
;; (`api-insert-new-block!`), then left

(def ^:private embeds-q
  "The blocks on block `?u`'s page that embed another, and the text of the
  block each embeds."
  "[:find ?e ?t :in $ ?u :where [?b :block/uuid ?u] [?b :block/page ?p] [?e :block/page ?p] [?e :block/link ?l] [?l :block/title ?t]]")

(deftest node-embed-then-typing-while-the-insert-reply-is-held-saves-the-text
  (testing "/Node embed, a block chosen, then typing, before the embed's reply"
    (let [[_a b] (blocks! ["alpha" "beta"])]
      (edit-at-end! b "beta")
      (util/input-command "node embed")
      (util/press-seq "alpha" {:delay 20})
      (w/wait-for "a.menu-link.chosen:has-text('alpha')")
      (mark! :all)
      (k/enter)
      (held! b "beta ")
      (type-then-release! "fresh")
      (is (ui-is? "no editor" {"editor" nil "menus" []}) (format "the embed chosen, the editor left (%s)" (pr-str (ui-state))))
      (is (= "beta fresh" (db-title b)) "the text typed meanwhile is saved")
      (is (= ["alpha"] (map second (db-value "the page's embeds" embeds-q b))) "alpha's embed inserted once"))))

;; ---------------------------------------------------------------------------
;; /Add comment in an empty block: the block becomes the comments area, the
;; editor left for its reply box

(def ^:private comments-tag ":logseq.class/Comments")

(deftest add-comment-in-an-empty-block-then-typing-while-the-reply-is-held-saves-the-text
  (testing "/Add comment in an empty block, then typing, before the tag's reply"
    (let [[_a b] (blocks! ["alpha" ""])]
      (edit-at-end! b "")
      (mark! :all)
      (util/input-command "add comment")
      (held! b "")
      (type-then-release! "fresh")
      (is (contains? (tags-of b) comments-tag) "the block is the comments area")
      (is (= "fresh" (db-title b)) "the text typed meanwhile is the area's title")
      (is (not= b (get (ui-state) "editor")) "the editor left the block"))))

;; ---------------------------------------------------------------------------
;; A table's title cell: edited in a popup, Enter saves it, then leaves the
;; editor for the cell (views.cljs). Not exposed: the popup, hidden on the
;; save's reply, saves the block again as it closes (`on-after-hide`, run
;; then and there), with the text typed meanwhile, before the editor leaves

(deftest table-title-cell-enter-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "a tag's table, a row's title edited, Enter, then typing, before the save's reply"
    (let [tag (str "Rowtag" (rand-int 100000))]
      (b/new-blocks ["row one"])
      (util/set-tag tag)
      (mark! nil)
      (util/exit-edit)
      (wait-for-quiet!)
      (let [[r] (util/page-value "the page's blocks" page-block-ids-js nil)]
        (page/goto-page tag)
        (w/click ".ls-table-cell .table-block-title:has-text('row one')")
        (util/wait-for-page-fn! "the row's title edited"
                                "(id) => document.querySelector('.editor-wrapper textarea')?.id === 'edit-block-' + id"
                                r)
        (util/move-cursor-to-end)
        (util/press-seq " edited" {:delay 10})
        (mark! :saves)
        (k/enter)
        (held! r "row one edited")
        (type-then-release! " fresh")
        (is (ui-is? "no editor" {"editor" nil "dialog" false}) (format "Enter leaves the editor (%s)" (pr-str (ui-state))))
        (is (= "row one edited fresh" (db-title r)) "the text saved and the text typed meanwhile are both saved")
        (is (= 1 (count (tags-of r))) "the row keeps its tag, no other")))))

;; ---------------------------------------------------------------------------
;; Quick add: "Add to today" saves the block, then moves the Quick add
;; page's blocks to today's journal and closes the dialog
;; (`quick-add-blocks!`). Not exposed: the click on the button is a click
;; outside the editor too, which leaves it once its save is in, the text
;; typed meanwhile saved first (mobile's button closes the editor first).
;; Only mobile opens the dialog itself; here it's opened through the app's
;; event, which only a dev build exposes.

(def ^:private open-quick-add-js
  "Opens the Quick add dialog (`:dialog/quick-add`), if the build exposes
  the app's namespaces (a dev build). Returns whether it could."
  "() => { const c = window.cljs?.core, s = window.frontend?.state;
           if (!c || !s || !s.pub_event_BANG_) return false;
           s.pub_event_BANG_(c.PersistentVector.fromArray([c.keyword('dialog', 'quick-add')], true));
           return true; }")

(def ^:private journal-day-q
  "[:find ?d . :in $ ?u :where [?b :block/uuid ?u] [?b :block/page ?p] [?p :block/journal-day ?d]]")

(def ^:private quick-add-editor-js
  "() => { const e = document.querySelector('.ls-dialog-quick-add .editor-wrapper textarea');
           return e ? { id: e.id.slice('edit-block-'.length), value: e.value } : null; }")

(deftest quick-add-then-typing-while-the-save-reply-is-held-saves-the-text
  (testing "Quick add, a block typed, \"Add to today\", then, back in it, typing, before the save's reply"
    (util/exit-edit)
    (if-not (util/page-value "open the Quick add dialog" open-quick-add-js nil)
      (println "quick-add-then-typing-while-the-save-reply-is-held-saves-the-text: skipped, no dev build")
      (do
        (w/wait-for ".ls-dialog-quick-add")
        (frames! 10)
        (when-not (util/page-value "the editor in the dialog" quick-add-editor-js nil)
          (w/click ".ls-dialog-quick-add .block-add-button"))
        (util/wait-for-page-fn! "an editor in the dialog" (str "() => !!(" quick-add-editor-js ")()") nil)
        ;; a new block, if the editor is on one with text
        (when-not (string/blank? (get (util/page-value "the editor in the dialog" quick-add-editor-js nil) "value"))
          (util/move-cursor-to-end)
          (k/enter)
          (util/wait-for-page-fn! "an empty block" (str "() => (" quick-add-editor-js ")()?.value === ''") nil))
        (let [id (get (util/page-value "the editor in the dialog" quick-add-editor-js nil) "id")]
          (util/press-seq "qa one" {:delay 10})
          (mark! :saves)
          ;; also a click outside the editor, which saves it and leaves it
          (w/click ".ls-dialog-quick-add button:has-text('Add to today')")
          (held! id "qa one")
          (w/click ".ls-dialog-quick-add .editor-wrapper textarea")
          (util/move-cursor-to-end)
          (type-then-release! " fresh")
          (is (ui-is? "the dialog closed, no editor" {"dialog" false "editor" nil})
              (format "the blocks added, the dialog closes (%s)" (pr-str (ui-state))))
          (is (= "qa one fresh" (db-title id)) "the text saved and the text typed meanwhile are both saved")
          (is (some? (db-value "the block's journal day" journal-day-q id)) "the block is in today's journal"))))))
