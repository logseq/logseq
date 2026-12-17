(ns logseq.e2e.tag-basic-test
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest testing is use-fixtures run-test run-tests]]
            [logseq.e2e.api :refer [ls-api-call!]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
            [logseq.e2e.util :as util]
            [wally.main :as w]
            [wally.repl :as repl]))

(use-fixtures :once fixtures/open-page)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph)

(defn add-new-tags
  [title-prefix]
  (b/new-block (str title-prefix 1 " #" title-prefix "1"))
  (k/esc)
  (assert/assert-non-editor-mode)
  (b/new-block (str title-prefix 2))
  (util/set-tag (str title-prefix 2)))

(deftest new-tag-test
  (add-new-tags "tag-test-"))

(defn- pages-named
  "Ids of the pages and tags named `page-name`, whatever the case."
  [page-name]
  (ls-api-call! :datascript_query
                (format "[:find [?e ...] :where [?e :block/name %s]]"
                        (pr-str (string/lower-case page-name)))))

(defn- assert-one-tag
  "Once the block shows `#tag-name`, the graph holds one page of that name, a tag."
  [tag-name]
  (assert/assert-is-visible (format ".ls-page-blocks .ls-block a.tag[data-ref='%s']" tag-name))
  ;; a second one would come from a save sent with the first
  (util/wait-timeout 500)
  (let [ids (pages-named tag-name)]
    (is (= 1 (count ids)) (str "pages named " tag-name ": " (pr-str ids)))
    (is (seq (ls-api-call! :editor.getTag tag-name)))))

(deftest esc-on-a-new-tag-makes-one-tag
  (testing "`#lec` with the tag picker open, Esc, then leaving the block makes one tag lec"
    (util/press-seq "#lec" {:delay 20})
    (assert/assert-is-visible "a.menu-link:has-text('New tag')")
    (is (empty? (pages-named "lec")) "nothing is made while typing")
    (k/esc)
    (util/exit-edit)
    (assert-one-tag "lec")))

(defn- press-at-once!
  "`n` keydowns on the editor in one task, before any save lands (keys
  pressed one by one wait out slow-mo in between). `init` is the
  KeyboardEvent's, as JS."
  [init n]
  (w/eval-js
   (format "(() => { const el = document.querySelector('%s');
              for (let i = 0; i < %d; i++)
                el.dispatchEvent(new KeyboardEvent('keydown', Object.assign({bubbles: true, cancelable: true}, %s))); })()"
           util/editor-q n init)))

(deftest repeated-esc-on-a-new-tag-makes-one-tag
  (testing "Esc pressed again before the block's save lands makes one tag"
    ;; filled: no tag picker to take the Esc
    (b/save-block "#lec-again")
    (assert/assert-is-hidden "a.menu-link:has-text('New tag')")
    (press-at-once! "{key: 'Escape', code: 'Escape'}" 3)
    (assert/assert-non-editor-mode)
    (assert-one-tag "lec-again")))

(deftest clicking-another-block-after-a-new-tag-makes-one-tag
  (testing "a click into another block, which saves on pointerdown and again on leaving, makes one tag"
    (b/new-block "other block")
    ;; filled: with the tag picker open, the pointerdown save waits
    (b/new-block "#lec-switch")
    (assert/assert-is-hidden "a.menu-link:has-text('New tag')")
    (w/click (.first (loc/filter ".ls-page-blocks .block-content" :has-text "other block")))
    (util/exit-edit)
    (assert-one-tag "lec-switch")))

(deftest held-arrow-down-on-a-new-tag-makes-one-tag
  (testing "ArrowDown held, so it repeats before the block's save lands, makes one tag"
    (b/new-block "top")
    (b/new-block "below")
    (w/click (.first (loc/filter ".ls-page-blocks .block-content" :has-text "top")))
    ;; filled: no tag picker to take the keys
    (b/save-block "top #lec-down")
    ;; keyCode: the shortcut handler that moves between blocks reads only that
    (press-at-once! "{key: 'ArrowDown', code: 'ArrowDown', keyCode: 40}" 2)
    (assert/assert-is-visible (loc/filter util/editor-q :has-text "below"))
    (util/exit-edit)
    (assert-one-tag "lec-down")))
