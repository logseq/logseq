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

(defn- popup-row-tones
  "The popup's chosen row as its label (slate-12) and value (slate-11)."
  []
  (w/eval-js "(() => {
     const row = document.querySelector('a.menu-link.chosen');
     return [row.querySelector('.text-gray-12').textContent, row.querySelector('.text-gray-11').textContent];
   })()"))

(deftest new-tag-row-reads-like-the-tag-picker
  (testing "`#`: New tag: then the typed name in curly quotes, a tone lighter"
    (util/press-seq "#copytag951" {:delay 20})
    (assert/assert-is-visible "a.menu-link.chosen:has-text('New tag: “copytag951”')")
    (is (= ["New tag:" "“copytag951”"] (popup-row-tones)))
    (k/esc)
    (util/exit-edit)))

(deftest new-page-row-reads-like-the-tag-picker
  (testing "`[[`: New page:, the same"
    (util/press-seq "[[copypage951" {:delay 20})
    (assert/assert-is-visible "a.menu-link.chosen:has-text('New page: “copypage951”')")
    (is (= ["New page:" "“copypage951”"] (popup-row-tones)))
    (k/esc)
    (util/exit-edit)))

(def ^:private esc-key "{key: 'Escape', code: 'Escape'}")

;; keyCode: the shortcut handler that moves between blocks reads only that
(def ^:private down-key "{key: 'ArrowDown', code: 'ArrowDown', keyCode: 40}")

(def ^:private right-key "{key: 'ArrowRight', code: 'ArrowRight', keyCode: 39}")

(defn- press-at-once!
  "Keydowns on the editor in one task, before any save lands (keys pressed
  one by one wait out slow-mo in between): `inits`, their
  KeyboardEvent inits as JS."
  [inits]
  (w/eval-js
   (format "(() => { const el = document.querySelector('%s');
              for (const init of [%s])
                el.dispatchEvent(new KeyboardEvent('keydown', Object.assign({bubbles: true, cancelable: true}, init))); })()"
           util/editor-q (string/join ", " inits))))

(deftest repeated-esc-on-a-new-tag-makes-one-tag
  (testing "Esc pressed again before the block's save lands makes one tag"
    ;; filled: no tag picker to take the Esc
    (b/save-block "#lec-again")
    (assert/assert-is-hidden "a.menu-link:has-text('New tag')")
    (press-at-once! (repeat 3 esc-key))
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

(defn- press-in-turn!
  "Like press-at-once!, but each key in a task of its own (a timeout apart),
  so each one's handling has started before the next: still before a save
  lands."
  [inits]
  (w/eval-js
   (format "(() => { const el = document.querySelector('%s');
              const press = ([init, ...rest]) => {
                if (!init) return;
                el.dispatchEvent(new KeyboardEvent('keydown', Object.assign({bubbles: true, cancelable: true}, init)));
                setTimeout(() => press(rest), 0); };
              press([%s]); })()"
           util/editor-q (string/join ", " inits))))

(defn- press-on-a-new-tag-at-once!
  "In a block over another, fills in `#tag-name` (no tag picker to take the
  keys), then presses `inits` at once."
  [tag-name inits]
  (b/new-block "top")
  (b/new-block "below")
  (w/click (.first (loc/filter ".ls-page-blocks .block-content" :has-text "top")))
  (b/save-block (str "top #" tag-name))
  (press-at-once! inits))

(deftest held-arrow-down-on-a-new-tag-makes-one-tag
  (testing "ArrowDown held, so it repeats before the block's save lands, makes one tag"
    (press-on-a-new-tag-at-once! "lec-down" [down-key down-key])
    (assert/assert-is-visible (loc/filter util/editor-q :has-text "below"))
    (util/exit-edit)
    (assert-one-tag "lec-down")))

(deftest held-arrow-right-at-the-end-on-a-new-tag-makes-one-tag
  (testing "ArrowRight held at the block's end, so it repeats before the save lands, makes one tag"
    (press-on-a-new-tag-at-once! "lec-right" [right-key right-key])
    (assert/assert-is-visible (loc/filter util/editor-q :has-text "below"))
    (util/exit-edit)
    (assert-one-tag "lec-right")))

(deftest esc-right-after-arrow-down-on-a-new-tag-leaves-editing
  (testing "Esc hard on ArrowDown, before the block's save lands, leaves editing (and makes one tag)"
    (press-on-a-new-tag-at-once! "lec-down-esc" [down-key esc-key])
    (assert/assert-non-editor-mode)
    (testing "with the block moved to selected"
      (assert/assert-selected-block-text "below")
      (is (= 1 (.count (w/-query ".ls-page-blocks .ls-block.selected")))))
    (assert-one-tag "lec-down-esc")))

(deftest arrow-down-right-after-esc-on-a-new-tag-leaves-editing
  (testing "ArrowDown hard on Esc, before the block's save lands, doesn't take editing back (one tag)"
    (press-on-a-new-tag-at-once! "lec-esc-down" [esc-key down-key])
    (assert/assert-non-editor-mode)
    (assert-one-tag "lec-esc-down")))

(deftest arrow-down-just-after-esc-on-a-new-tag-leaves-editing
  (testing "ArrowDown in the task after Esc's, before Esc's save lands, doesn't take editing back (one tag)"
    (b/new-block "top")
    (b/new-block "below")
    (w/click (.first (loc/filter ".ls-page-blocks .block-content" :has-text "top")))
    (b/save-block "top #lec-esc-then-down")
    (press-in-turn! [esc-key down-key])
    (assert/assert-non-editor-mode)
    (assert-one-tag "lec-esc-then-down")))

(deftest esc-just-after-arrow-down-on-a-new-tag-selects-the-block-moved-to
  (testing "Esc in the task after ArrowDown's, before the save lands, leaves editing with the block moved to selected"
    (b/new-block "top")
    (b/new-block "below")
    (w/click (.first (loc/filter ".ls-page-blocks .block-content" :has-text "top")))
    (b/save-block "top #lec-down-then-esc")
    (press-in-turn! [down-key esc-key])
    (assert/assert-non-editor-mode)
    (assert/assert-selected-block-text "below")
    (is (= 1 (.count (w/-query ".ls-page-blocks .ls-block.selected"))))
    (assert-one-tag "lec-down-then-esc")))
