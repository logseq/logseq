(ns logseq.e2e.block
  (:require [clojure.string :as string]
            [clojure.test :refer [is]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
            [logseq.e2e.util :as util]
            [wally.main :as w]
            [wally.repl :as repl]))

(defn open-last-block
  "Open the last existing block or pressing add button to create a new block"
  [& {:keys [in-retry?]}]
  (util/double-esc)
  (assert/assert-in-normal-mode?)

  (let [blocks-count (util/page-blocks-count)
        last-block (-> (if (zero? blocks-count)
                         (w/query ".ls-page-blocks .block-add-button")
                         (w/query ".ls-page-blocks .page-blocks-inner .ls-block .block-content"))
                       (last))]
    (w/click last-block)
    (if in-retry?
      (assert/assert-editor-mode)
      (try
        (assert/assert-editor-mode)
        (catch Error _e
          (open-last-block {:in-retry? true}))))))

(defn save-block
  [text]
  (assert/assert-have-count util/editor-q 1)
  (w/click util/editor-q)
  (w/fill util/editor-q text)
  (assert/assert-is-visible (loc/filter util/editor-q :has-text text)))

(defn new-block
  [title & [in-retry?]]
  (let [editor (util/get-editor)]
    (when-not editor (open-last-block))
    (let [last-id (.getAttribute (w/-query ".editor-wrapper textarea") "id")]
      (is (some? last-id))
      (k/press "Control+e")
      (k/enter)
      (try
        (assert/assert-is-visible
         (loc/filter ".editor-wrapper"
                     :has "textarea"
                     :has-not (str "#" last-id)))
        (assert/assert-editor-mode)
        (save-block title)
        (catch Throwable e
          (if in-retry?
            (throw (ex-info
                    "new-block exception"
                    {:current-id (.getAttribute (w/-query ".editor-wrapper textarea") "id")
                     :last-id last-id}
                    e))
            (do (prn :retry-new-block title)
                (new-block title true))))))))

;; TODO: support tree
(defn new-blocks
  [titles]
  (let [editor? (util/get-editor)]
    (when-not editor? (open-last-block))
    (let [value (util/get-edit-content)]
      (if (string/blank? value)         ; empty block
        (save-block (first titles))
        (new-block (first titles))))
    (doseq [title (rest titles)]
      (new-block title))))

(def ^:private editing-block-id-js
  "The uuid of the block the editor is on, or null while there's no editor."
  "() => {
     const editor = document.querySelector('.editor-wrapper textarea');
     return editor && editor.id.startsWith('edit-block-') ? editor.id.slice('edit-block-'.length) : null;
   }")

(defn editing-block-id
  "The uuid of the block the editor is on, or nil while there's no editor."
  []
  (util/page-value "the editing block's id" editing-block-id-js nil))

(defn wait-editor-left
  "Waits for the editor to be on a block other than `id`, after `what` asked
  the app to edit another block."
  [id what]
  (util/wait-for-page-fn!
   (format "%s: the editor on a block other than %s" what id)
   (str "(id) => { const now = (" editing-block-id-js ")(); return now !== null && now !== id; }")
   id))

(defn- edit-adjacent-block
  [press key-name]
  (let [id (editing-block-id)]
    (press)
    (wait-editor-left id key-name)))

(defn edit-prev-block
  "ArrowUp at the editor's first line: the app saves the block, then edits
  the block above it. Waits for the editor to be on that other block, as
  the next key is meant for it."
  []
  (edit-adjacent-block k/arrow-up "ArrowUp"))

(defn edit-next-block
  "ArrowDown at the editor's last line, as `edit-prev-block` for the block
  below."
  []
  (edit-adjacent-block k/arrow-down "ArrowDown"))

(def ^:private selected-blocks-js
  "The distinct ids of the selected blocks, not counting those inside another
  selected block, and whether a block shows before the first of them; null
  while an editor is in the page."
  "() => {
     if (document.querySelector('.editor-wrapper textarea')) return null;
     const selected = [...document.querySelectorAll('.ls-block.selected[blockid]')]
       .filter(b => !b.parentElement.closest('.ls-block.selected'));
     const first = selected[0];
     const scope = first && first.closest('.page-blocks-inner');
     return {ids: [...new Set(selected.map(b => b.getAttribute('blockid')))],
             hasPrev: !!scope && [...scope.querySelectorAll('.ls-block[blockid]')].indexOf(first) > 0};
   }")

(defn delete-blocks
  "Delete the current block if in editing mode, otherwise, delete all the
  selected blocks. Deleting is an outliner transaction, after which the app
  edits the block before them: waits for the blocks to leave the page, and
  for that editor where there is a block before them."
  []
  ;; an editor (null), or selected blocks, to delete
  (util/wait-for-page-fn! "delete-blocks: an editor, or blocks selected"
                          (str "() => { const s = (" selected-blocks-js ")(); return s === null || s.ids.length > 0; }")
                          nil)
  (when (util/get-editor)
    (util/exit-edit))
  (util/wait-for-page-fn! "delete-blocks: blocks selected, no editor"
                          (str "() => { const s = (" selected-blocks-js ")(); return !!s && s.ids.length > 0; }")
                          nil)
  (let [{:strs [ids hasPrev]} (util/page-value "delete-blocks: the selected blocks" selected-blocks-js nil)]
    (k/backspace)
    (util/wait-for-page-fn!
     (format "delete-blocks: blocks %s gone from the page%s" (vec ids) (if hasPrev ", an editor shown" ""))
     (str "([ids, hasPrev]) => ids.every(id => !document.querySelector('.ls-block[blockid=\"' + id + '\"]'))"
          " && (!hasPrev || !!document.querySelector('.editor-wrapper textarea'))")
     [(vec ids) (boolean hasPrev)])))

(def ^:private delete-at-end-before-js
  "The editor's id, value and text content, and the page's block count;
  null while there's no editor."
  "() => {
     const e = document.querySelector('.editor-wrapper textarea');
     if (!e) return null;
     return {id: e.id, value: e.value, text: e.textContent,
             n: document.querySelectorAll('.ls-page-blocks .page-blocks-inner .ls-block[blockid]').length};
   }")

(defn delete-at-end
  "Delete at the end of the editing block, which joins it with the next
  block (its first child, else its next sibling): an outliner transaction.
  When this block is empty the app deletes it and moves the editor to the
  next block; otherwise it deletes the next block and keeps the editor here,
  with the joined text. The page drops the deleted block on the db worker's
  broadcast, but the app moves or refills the editor only after the worker's
  reply, which comes later when the worker is busy. Waits for one block fewer
  and the editor moved, or its value and its text (what the tests read)
  changed. With text here and an empty next block the text stays the same,
  so the reply leaves no sign: the wait then runs to its bound and says so
  (no test does that). The caller checks what was joined."
  []
  (let [{:strs [id value text n]} (or (util/page-value "Delete at the end: the editor and the page's block count"
                                                       delete-at-end-before-js nil)
                                      (throw (ex-info "delete-at-end: no editor to delete at the end of" {})))
        want (int (dec n))]
    (k/delete)
    (util/wait-for-page-fn
     (format "Delete at the end: %d blocks in the page, the editor off %s or its text no longer %s"
             want id (pr-str text))
     "([n, id, value, text]) => {
        const e = document.querySelector('.editor-wrapper textarea');
        return document.querySelectorAll('.ls-page-blocks .page-blocks-inner .ls-block[blockid]').length === n
          && !!e && (e.id !== id || (e.value !== value && e.textContent !== text));
      }"
     [want id value text])))

(defn assert-blocks-visible
  "blocks - coll of :block/title"
  [blocks]
  (doseq [block blocks]
    (assert/assert-is-visible (format ".ls-page-blocks .ls-block :text('%s')" block))))

(defn jump-to-block
  [block-text]
  (w/click (w/find-one-by-text ".ls-block .block-content" block-text)))

(defn wait-editor-text
  [text]
  (assert/assert-have-count util/editor-q 1)
  (w/wait-for (format ".editor-wrapper textarea:text('%s')" text)))

(def copy #(k/press "ControlOrMeta+c" {:delay 100}))
(def paste #(k/press "ControlOrMeta+v" {:delay 100}))

(def ^:private clipboard-holds-js
  "True once the system clipboard reads `want`. A read is async, so each
  check starts one and looks at what the last one found."
  "(want) => {
     navigator.clipboard.readText().then(t => { window.__e2eClipboard = t; }, () => {});
     return window.__e2eClipboard === want;
   }")

(defn copy-block-ref
  "Copy with no text selected in the editor: the app saves the block, then
  writes a ref to it to the clipboard, after the save. Waits for the
  clipboard to hold that ref, as a paste reads the clipboard as it is then.
  Returns the ref."
  []
  (let [id (editing-block-id)
        ref (str "[[" id "]]")]
    (util/page-value "copy: forget the clipboard read before" "() => { window.__e2eClipboard = undefined; }" nil)
    (copy)
    (util/wait-for-page-fn! (format "copy: the clipboard holds %s, the ref to the editing block" ref)
                            clipboard-holds-js ref)
    ref))

(defn paste-ref
  "Paste `ref`, as `copy-block-ref` returns it, in the editor. The app reads
  the clipboard async, then inserts it into the block being edited: waits
  for the editor to hold the ref, as Esc or a move before that loses it."
  [ref]
  (paste)
  (util/wait-for-page-fn!
   (format "paste: the editor holds %s" ref)
   "(ref) => { const e = document.querySelector('.editor-wrapper textarea'); return !!e && e.value.includes(ref); }"
   ref))

(def undo #(k/press "ControlOrMeta+z" {:delay 100}))
(def redo #(k/press "ControlOrMeta+y" {:delay 100}))

(def ^:private editing-block-parent-js
  "The blockid of the block the editing block `id` renders under (nil at a
  page's top), or false while its editor isn't in the page."
  "(id) => {
     const editor = document.getElementById('edit-block-' + id);
     const block = editor && editor.closest('.ls-block');
     if (!block) return false;
     const parent = block.parentElement && block.parentElement.closest('.ls-block');
     return parent ? parent.getAttribute('blockid') : null;
   }")

(defn- indent-outdent
  "Tab or Shift+Tab in the editor, then checks the editor moved right or
  left. Indenting is an outliner transaction the app renders later: it waits
  for the editing block to render under another block first."
  [indent?]
  (util/wait-for-page-fn! (str (if indent? "indent" "outdent") ": an editor shown")
                          "() => { const e = document.querySelector('.editor-wrapper textarea'); return !!e && e.getClientRects().length > 0; }"
                          nil)
  (let [editor (util/get-editor)
        id (editing-block-id)
        parent (util/page-value (str "the block editing block " id " renders under") editing-block-parent-js id)
        [x1 _] (util/bounding-xy editor)
        _ (if indent? (k/tab) (k/shift+tab))
        ;; a nil parent (the page's top) reaches the page as undefined, not
        ;; null: compare both as null
        moved? (util/wait-for-page-fn
                (format "%s: block %s rendered with its editor under a block other than %s"
                        (if indent? "indent" "outdent") id (pr-str parent))
                (str "([id, parent]) => { const p = (" editing-block-parent-js ")(id);"
                     " return p !== false && (p ?? null) !== (parent ?? null); }")
                [id parent])
        [x2 _] (some-> (util/get-editor) util/bounding-xy)
        msg (str (if indent? "indent" "outdent") " moved the editor from x " x1 " to " x2
                 (when-not moved? ", its block never rendered under another block"))]
    (if indent?
      (is (and x2 (< x1 x2)) msg)
      (is (and x2 (> x1 x2)) msg))))

(defn indent
  []
  (indent-outdent true))

(defn outdent
  []
  (indent-outdent false))

(defn toggle-property
  [property-title property-value]
  (k/press (if util/mac? "ControlOrMeta+p" "Control+Alt+p"))
  (w/fill ".ls-property-dialog .ls-property-input input" property-title)
  (w/wait-for (format "#ac-0.menu-link:has-text('%s')" property-title))
  (k/enter)
  (util/wait-timeout 100)
  (w/click (w/-query ".ls-property-dialog .ls-property-input input"))
  (util/wait-timeout 100)
  (util/input property-value)
  (w/wait-for (format "#ac-0.menu-link:has-text('%s')" property-value))
  (k/enter))

(defn select-blocks
  "Shift+ArrowUp `n` times: from the editor, selects its block, then each
  block above; from selected blocks, adds the blocks above them. Each press
  extends the selection the one before made (the first from the editor only
  once the app saved the block and left editing), so it waits for that
  selection, one block more, before the next press."
  [n]
  (let [start (count (get (util/page-value "select-blocks: the blocks selected before" selected-blocks-js nil) "ids"))]
    (dotimes [i n]
      (let [want (+ start i 1)]
        (k/press "Shift+ArrowUp" {:delay 20})
        (util/wait-for-page-fn!
         (format "select-blocks: %d blocks selected, no editor (press %d of %d)" want (inc i) n)
         (str "(n) => { const s = (" selected-blocks-js ")(); return !!s && s.ids.length === n; }")
         (int want))))))

(def ^:private page-block-ids-js
  "The ids of the page's blocks, in the order they show."
  "() => [...document.querySelectorAll('.ls-page-blocks .page-blocks-inner .ls-block[blockid]')].map(b => b.getAttribute('blockid'))")

(defn move-selected-blocks
  "Alt+Shift+ArrowUp or Down (Meta on macOS) on the selected blocks. Moving
  is an outliner transaction the next move starts from: waits for the page
  to show the same blocks in another order."
  [up?]
  (let [before (util/page-value "move: the page's blocks before" page-block-ids-js nil)]
    (k/press (str (if util/mac? "Meta" "Alt") (if up? "+Shift+ArrowUp" "+Shift+ArrowDown")) {:delay 20})
    (util/wait-for-page-fn
     (format "move %s: the page's blocks %s in another order" (if up? "up" "down") (vec before))
     (str "(before) => { const now = (" page-block-ids-js ")();"
          " return now.length === before.length && now.some((id, i) => id !== before[i])"
          " && [...now].sort().join() === [...before].sort().join(); }")
     (vec before))))
