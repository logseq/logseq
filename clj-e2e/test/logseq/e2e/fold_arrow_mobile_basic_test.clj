(ns logseq.e2e.fold-arrow-mobile-basic-test
  "Narrow/mobile fold-on-right layout: childless blocks must not show a fold arrow
   in query List results, with a Text property, or nested under a parent.
   https://github.com/logseq/db-test/issues/1567"
  (:require [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.api :refer [ls-api-call!]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
            [logseq.e2e.page :as page]
            [logseq.e2e.util :as util]
            [wally.main :as w]))

(def ^:private iphone-ua
  "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")

(def ^:private narrow-width 560)
(def ^:private narrow-height 844)

(defn- enable-narrow-fold-layout!
  []
  (let [pw-page (w/get-page)]
    (.addInitScript
     (.context pw-page)
     (str "Object.defineProperty(navigator, 'userAgent', {configurable: true, get() { return "
          (pr-str iphone-ua)
          "; }});"))
    (.setViewportSize pw-page (int narrow-width) (int narrow-height))
    (util/refresh-until-graph-loaded)
    (assert/assert-is-visible "main.ls-fold-button-on-right")))

(defn- open-page-with-narrow-fold-layout
  [f]
  (fixtures/open-page
   (fn []
     (enable-narrow-fold-layout!)
     (f))))

(use-fixtures :once open-page-with-narrow-fold-layout)
(use-fixtures :each fixtures/new-logseq-page fixtures/validate-graph)

(defn- block-q
  [uuid]
  (format "#ls-block-%s" uuid))

(defn- page-block-q
  [uuid]
  (format ".ls-page-blocks #ls-block-%s" uuid))

(defn- own-fold-arrow-q
  [q]
  (str q " > .block-main-container > .block-control-wrap .rotating-arrow"))

(defn- haschild
  [q]
  (.getAttribute (w/-query q) "haschild"))

(defn- wait-block!
  [uuid]
  (assert/assert-is-visible (block-q uuid)))

(defn- assert-own-fold-arrow-hidden
  [q]
  (assert/assert-is-hidden (own-fold-arrow-q q)))

(defn- assert-own-fold-arrow-visible
  [q]
  (assert/assert-is-visible (own-fold-arrow-q q)))

(defn- expand-query-if-collapsed!
  []
  (util/double-esc)
  (when-not (w/visible? ".custom-query-results")
    (w/click ".ls-page-blocks .rotating-arrow.collapsed")
    (assert/assert-is-visible ".custom-query-results")))

(defn- select-list-view!
  []
  (when-not (w/visible? ".custom-query-results .view-action-type .ls-icon-list")
    (w/click ".custom-query-results .view-action-type")
    (w/click (util/get-by-text "List View" true)))
  (assert/assert-is-visible ".custom-query-results .view-action-type .ls-icon-list"))

(defn- create-advanced-query!
  [query]
  (b/new-block "")
  (util/input-command "advanced query")
  (when-not (w/visible? "pre.CodeMirror-line")
    (w/click ".ls-query-setting"))
  (w/click (.first (w/-query "pre.CodeMirror-line")))
  (k/press "ControlOrMeta+a")
  (util/input query)
  (k/esc)
  (util/double-esc))

(defn- append-block!
  [page-name title]
  (let [block (ls-api-call! :editor.appendBlockInPage page-name title)
        uuid (get block "uuid")]
    (is (string? uuid) title)
    (wait-block! uuid)
    uuid))

(deftest query-list-childless-task-has-no-fold-arrow-test
  (testing "a childless TODO has no fold arrow, including in query List results"
    (let [task-title "a scheduled task"
          query-page "query fold-arrow page"
          page-name (page/get-page-name)
          task-uuid (append-block! page-name task-title)
          task-q (page-block-q task-uuid)]
      (w/click (format "#block-content-%s" task-uuid))
      (assert/assert-editor-mode)
      (util/set-tag "Task")
      (util/exit-edit)
      (assert/assert-is-visible task-q)
      (is (= "false" (haschild task-q)))
      (assert-own-fold-arrow-hidden task-q)

      (page/new-page query-page)
      (create-advanced-query! "(task TODO)")
      (expand-query-if-collapsed!)
      (assert/assert-is-visible
       (loc/filter ".custom-query-results" :has-text "Live query (1)"))
      (select-list-view!)
      (let [query-q ".ls-page-blocks .ls-block:has(.custom-query-results)"
            result-q (format ".custom-query-results #ls-block-%s" task-uuid)]
        (assert-own-fold-arrow-visible query-q)
        (assert/assert-is-visible result-q)
        (is (= "false" (haschild result-q)))
        (assert-own-fold-arrow-hidden result-q))

      (page/goto-page page-name)
      (assert/assert-is-visible task-q)
      (is (= "false" (haschild task-q)))
      (assert-own-fold-arrow-hidden task-q)
      (assert/assert-is-hidden
       (str task-q " > .block-main-container > .block-control-wrap .rotating-arrow.collapsed")))))

(deftest text-vs-checkbox-and-nested-checkbox-fold-arrows-test
  (testing "Text and Checkbox property blocks, including a nested Checkbox, have no fold arrow"
    (let [page-name (page/get-page-name)
          text-title "block with text property"
          checkbox-title "block with checkbox property"
          parent-title "parent block"
          nested-title "nested checkbox block"
          text-uuid (append-block! page-name text-title)
          checkbox-uuid (append-block! page-name checkbox-title)
          parent-uuid (append-block! page-name parent-title)
          nested (ls-api-call! :editor.insertBlock parent-uuid nested-title {:sibling false})
          nested-uuid (get nested "uuid")
          text-q (page-block-q text-uuid)
          checkbox-q (page-block-q checkbox-uuid)
          parent-q (page-block-q parent-uuid)
          nested-q (page-block-q nested-uuid)]
      (wait-block! nested-uuid)
      (ls-api-call! :editor.upsertProperty "Note" {:type "default"})
      (ls-api-call! :editor.upsertBlockProperty text-uuid "Note" "hello")
      (ls-api-call! :editor.upsertProperty "Checked" {:type "checkbox"})
      (ls-api-call! :editor.upsertBlockProperty checkbox-uuid "Checked" false)
      (ls-api-call! :editor.upsertBlockProperty nested-uuid "Checked" false)
      (w/wait-for (format "%s .property-k" text-q))
      (assert/assert-is-visible text-q)
      (assert/assert-is-visible checkbox-q)
      (assert/assert-is-visible nested-q)

      (is (= "false" (haschild text-q)))
      (is (= "false" (haschild checkbox-q)))
      (is (= "true" (haschild parent-q)))
      (is (= "false" (haschild nested-q)))

      (assert-own-fold-arrow-hidden text-q)
      (assert-own-fold-arrow-hidden checkbox-q)
      (assert-own-fold-arrow-visible parent-q)
      (assert-own-fold-arrow-hidden nested-q))))
