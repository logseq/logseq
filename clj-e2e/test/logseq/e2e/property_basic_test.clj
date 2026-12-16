(ns logseq.e2e.property-basic-test
  (:require [clojure.test :refer [deftest testing is use-fixtures run-test run-tests]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
            [logseq.e2e.page :as page]
            [logseq.e2e.util :as util]
            [wally.main :as w]))

(use-fixtures :once fixtures/open-page)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph)

(def ^:private property-types ["Text" "Number" "Date" "Date time" "Checkbox" "URL" "Node"])

(defn add-new-properties
  [title-prefix]
  (b/new-blocks (map #(str title-prefix "-" %) property-types))
  (doseq [property-type property-types]
    (let [property-name (str "p-" title-prefix "-" property-type)]
      (w/click (util/get-by-text (str title-prefix "-" property-type) true))
      (k/press "Control+e")
      (util/input-command "Add property")
      (w/click "input[placeholder]")
      (util/input property-name)
      (w/click (util/get-by-text "New option:" false))
      (assert/assert-is-visible (w/get-by-text "Select a property type"))
      (w/click (loc/and "span" (util/get-by-text property-type true)))
      (case property-type
        "Text" (do
                 (w/click (format ".property-pair:has-text('%s') > .ls-block" property-name))
                 (util/input "Text"))
        "Number" (do (assert/assert-is-visible (format "input[placeholder='%s']" (str "Set " property-name)))
                     (util/input "111")
                     (w/click (w/get-by-text "New option:")))
        ("Date time" "Date") (do
                              (assert/assert-is-visible ".ls-property-dialog")
                              (k/enter)
                              (k/esc))
        "Checkbox" nil
        "URL" nil
        "Node" (do
                 (w/click (w/get-by-text "Skip choosing tag"))
                 (util/input (str title-prefix "-Node-value"))
                 (w/click (w/get-by-text "New option:")))))))

(deftest new-property-test
  (let [title-prefix "new-property-test"]
    (add-new-properties title-prefix)))

(defn- open-tag-add-property
  [tag]
  (page/new-page tag)
  (page/convert-to-tag tag)
  (util/exit-edit)
  ;; open the tag's properties
  (util/repeat-until-visible 5 ".ls-new-property .jtrigger"
                             #(w/click (.first (w/-query ".ls-page-title a.block-control"))))
  (w/click ".ls-new-property .jtrigger")
  (assert/assert-is-visible "input[placeholder='Add property']"))

(deftest tag-property-toolbar-test
  (testing "a tag's new node property gets its type and its tag on the toolbar"
    (let [tag "Meeting-toolbar"
          property-name "attendees-toolbar"
          node-tag "Person-toolbar"]
      (open-tag-add-property tag)
      (util/input property-name)
      (w/click (w/get-by-text "New option:"))
      (assert/assert-is-visible (format ".ls-property-add.is-toolbar:has-text('%s')" property-name))
      (assert/assert-is-visible (w/get-by-text "Select a property type"))
      (w/click (loc/and "span" (util/get-by-text "Node" true)))
      (assert/assert-is-visible (w/get-by-text "Filter nodes by tag"))
      (assert/assert-is-visible ".ls-property-tag-filter")
      (assert/assert-is-visible (w/get-by-text "Skip choosing tag"))
      ;; not on the tag before its tag filter is chosen
      (assert/assert-have-count (format ".property-k:text('%s')" property-name) 0)
      (util/input node-tag)
      (w/click (w/get-by-text "New option:"))
      (assert/assert-is-visible (format ".property-k:text('%s')" property-name))
      (assert/assert-have-count ".ls-property-add.is-toolbar" 0)
      (page/goto-page node-tag)
      (assert/assert-is-visible ".ls-page-icon")))

  (testing "Esc while choosing the tag closes the toolbar and keeps the property"
    (let [tag "Meeting-toolbar-esc"
          property-name "organizer-toolbar"]
      (open-tag-add-property tag)
      (util/input property-name)
      (w/click (w/get-by-text "New option:"))
      (w/click (loc/and "span" (util/get-by-text "Node" true)))
      (assert/assert-is-visible ".ls-property-tag-filter")
      (k/esc)
      (assert/assert-have-count ".ls-property-add" 0)
      (assert/assert-is-visible (format ".property-k:text('%s')" property-name)))))
