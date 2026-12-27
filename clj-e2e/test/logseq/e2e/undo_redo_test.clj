(ns logseq.e2e.undo-redo-test
  (:require
   [clojure.set :as set]
   [clojure.test :refer [deftest testing is use-fixtures]]
   [logseq.e2e.assert :as assert]
   [logseq.e2e.block :as b]
   [logseq.e2e.fixtures :as fixtures]
   [logseq.e2e.keyboard :as k]
   [logseq.e2e.page :as p]
   [logseq.e2e.util :as util]
   [wally.main :as w]
   [wally.repl :as repl]))

(use-fixtures :once fixtures/open-page)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph)

(def ^:private page-blocks-settled-js
  "Page function, with `[texts, editing]`: whether the page's blocks, in
  order, read `texts`, with the editor on block `editing` (0-based). A block
  being edited reads its editor's value: it shows no title then."
  "([texts, editing]) => {
     const editor = document.querySelector('.editor-wrapper textarea');
     const edited = editor && editor.closest('.ls-block');
     const blocks = [...document.querySelectorAll('.ls-page-blocks .page-blocks-inner .ls-block[blockid]')];
     const text = (b) => {
       if (b === edited) return editor.value;
       const title = [...b.querySelectorAll('.block-title-wrap')].find(t => t.closest('.ls-block') === b);
       return title ? title.textContent : null;
     };
     return blocks.length === texts.length && blocks.indexOf(edited) === editing
       && blocks.every((b, i) => text(b) === texts[i]);
   }")

(defn- wait-page-blocks-settled
  "Paste, undo and redo are db worker transactions: the page shows their
  blocks once the worker's changes render, and then, on its reply, the app
  puts the editor on a block. An Esc before that reply leaves the editor
  coming back afterwards, and a read before the blocks render sees the
  blocks before. Waits for both: the blocks reading `texts`, with the editor
  on block `editing`. At the bound it prints the `E2E-WAIT-TIMEOUT` line and
  throws, failing the test: the blocks alone can read `texts` with the
  editor not back, and the caller's text assertion would pass on that."
  [what texts editing]
  (util/wait-for-page-fn!
   (format "%s: the page's blocks %s, the editor on block %d" what (pr-str texts) editing)
   page-blocks-settled-js [texts (int editing)]))

(deftest undo-redo-paste
  (testing "Undo redo paste blocks"
    (b/new-blocks ["b1" "b2"])
    (b/select-blocks 2)
    ;; the app shows the selection's action bar a moment after selecting;
    ;; new-block's Esc closes it only if it's there by then
    (assert/assert-is-visible ".selection-action-bar")
    (b/copy)
    (b/new-block "")
    (b/paste)
    ;; the paste fills the empty block and adds one, editing that one
    (wait-page-blocks-settled "paste" ["b1" "b2" "b1" "b2"] 3)
    (util/exit-edit)
    (is (= ["b1" "b2" "b1" "b2"] (util/get-page-blocks-contents)))
    (b/undo)
    ;; the editor back on the empty block the paste went into
    (wait-page-blocks-settled "undo (Ctrl+Z)" ["b1" "b2" ""] 2)
    (util/exit-edit)
    ;; Undoing the paste restores the empty block it was pasted into.
    (is (= ["b1" "b2" ""] (util/get-page-blocks-contents)))
    (b/redo)
    ;; the editor back on the last block the paste added
    (wait-page-blocks-settled "redo (Ctrl+Y)" ["b1" "b2" "b1" "b2"] 3)
    (util/exit-edit)
    (is (= ["b1" "b2" "b1" "b2"] (util/get-page-blocks-contents)))))
