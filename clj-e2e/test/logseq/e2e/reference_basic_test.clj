(ns logseq.e2e.reference-basic-test
  (:require
   [clojure.test :refer [deftest testing is use-fixtures]]
   [logseq.e2e.assert :as assert]
   [logseq.e2e.block :as b]
   [logseq.e2e.fixtures :as fixtures]
   [logseq.e2e.util :as util]
   [wally.repl :as repl]))

(use-fixtures :once fixtures/open-page)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph)

;; block references
(deftest self-reference
  (testing "self reference"
    (b/new-block "b2")
    (b/paste-ref (b/copy-block-ref))
    (util/exit-edit)
    (assert/assert-selected-block-text "b2")))

(deftest self-tag-block-reference
  (testing "self reference"
    (b/new-block "b2")
    (util/set-tag "task")
    (b/paste-ref (b/copy-block-ref))
    (util/exit-edit)
    (assert/assert-selected-block-text "b2")))

(deftest mutual-reference
  (testing "mutual reference"
    (b/new-blocks ["b1" "b2"])
    (util/set-tag "task")
    (let [b2-ref (b/copy-block-ref)]
      (b/edit-prev-block)
      (b/wait-editor-text "b1")
      (b/paste-ref b2-ref))
    (let [b1-ref (b/copy-block-ref)]
      (b/edit-next-block)
      (b/wait-editor-text "b2")
      (b/paste-ref b1-ref))
    (util/exit-edit)
    (b/assert-blocks-visible ["b1[[b2]]" "b2[[b1]]"])))

(deftest parent-reference
  (testing "parent reference"
    (b/new-blocks ["b1" "b2"])
    (util/set-tag "task")
    (b/indent)
    (let [b2-ref (b/copy-block-ref)]
      (b/edit-prev-block)
      (b/wait-editor-text "b1")
      (b/paste-ref b2-ref))
    (let [b1-ref (b/copy-block-ref)]
      (b/edit-next-block)
      (b/wait-editor-text "b2")
      (b/paste-ref b1-ref))
    (util/exit-edit)
    (b/assert-blocks-visible ["b1[[b2]]" "b2[[b1]]"])))

(deftest cycle-reference
  (testing "cycle reference"
    (b/new-blocks ["b1" "b2" "b3"])
    (util/set-tag "task")
    ;; a click edits b1 later, and the editor on b3 counts as editor mode
    ;; until then: wait for the editor to leave b3
    (let [b3-id (b/editing-block-id)]
      (b/jump-to-block "b1")
      (b/wait-editor-left b3-id "click b1"))
    (assert/assert-editor-mode)
    (let [b1-ref (b/copy-block-ref)]
      (b/edit-next-block)
      (b/wait-editor-text "b2")
      (b/paste-ref b1-ref))
    (let [b2-ref (b/copy-block-ref)]
      (b/edit-next-block)
      (b/wait-editor-text "b3")
      (b/paste-ref b2-ref))
    (let [b3-ref (b/copy-block-ref)
          b3-id (b/editing-block-id)]
      (b/jump-to-block "b1")
      (b/wait-editor-left b3-id "click b1")
      (assert/assert-editor-mode)
      (b/paste-ref b3-ref))
    (util/exit-edit)
    (b/assert-blocks-visible ["b1[[b3[[b2]]]]" "b2[[b1[[b3]]]]" "b3[[b2[[b1]]]]"])))

;; TODO: page references
