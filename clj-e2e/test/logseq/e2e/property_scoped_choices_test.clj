(ns logseq.e2e.property-scoped-choices-test
  (:require [clojure.test :refer [deftest is use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
            [logseq.e2e.page :as page]
            [logseq.e2e.util :as util]
            [wally.main :as w]
            [wally.repl :as repl]))

(use-fixtures :once fixtures/open-page)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph)

(defn- add-property
  [property-name]
  (b/new-blocks ["setup"])
  (w/click (util/get-by-text "setup" true))
  (k/press "Control+e")
  (util/input-command "Add property")
  (w/click "input[placeholder]")
  (util/input property-name)
  (w/click (w/get-by-text "New option:"))
  (w/click (loc/and "span" (util/get-by-text "Text" true)))
  (k/esc)
  (assert/assert-is-visible (format ".property-k:text('%s')" property-name)))

(defn- add-tag-property
  "Adds `property-name` to the tag from the Add tag property dialog. Picking
  it there shows its key (a `.property-k`) in the dialog, which closes a
  moment later, while the tag's row for it lands in the page. Waits for the
  dialog to be gone, so the next step's `.property-k` is the row's alone,
  then for that row."
  [property-name]
  (w/click "button:has-text('Add tag property')")
  (w/click "input[placeholder='Add or change property']")
  (util/input property-name)
  (w/click (loc/filter "a.menu-link" :has-text property-name))
  (assert/assert-have-count ".ls-property-dialog" 0)
  (assert/assert-is-visible (format ".property-k:text('%s')" property-name)))

(defn- open-choices-pane
  [property-name]
  (w/click (loc/filter ".property-k" :has-text property-name))
  (w/click (loc/filter "div[role='menuitem']" :has-text "Available choices")))

(defn- add-choice
  "`scope-to-tag?` scopes a choice added from a tag's properties to that tag
  (true) or makes it global (false). Leave it out where the form has no
  Scope choice to #tag box, e.g. on the property's own page."
  [property-name choice & {:keys [scope-to-tag?]}]
  (open-choices-pane property-name)
  (w/click (loc/filter "div[role='menuitem']" :has-text "Add choice"))
  (w/fill "input[placeholder='title']" choice)
  (when (some? scope-to-tag?)
    (let [scope-checkbox (w/-query "#scope-choice-to-tag")]
      (is (.isChecked scope-checkbox) "Scope choice to #tag starts ticked")
      (if scope-to-tag?
        (.check scope-checkbox)
        (.uncheck scope-checkbox))))
  (w/click "button:has-text('Save')")
  (k/esc))

(defn- hide-choice-for-tag
  [property-name choice tag]
  (open-choices-pane property-name)
  (util/wait-timeout 100)
  (w/click (format ".choices-list li:has-text('%s') button[title='More settings']" choice))
  (util/wait-timeout 100)
  (w/click (loc/filter "div[role='menuitem']" :has-text (str "Hide for #" tag)))
  (k/esc))

(defn- open-property-value-select
  [property-name]
  (w/click (format ".bottom-property-pill:has(.property-k:has-text('%s')) .property-value-container .jtrigger"
                   property-name))
  (assert/assert-is-visible (format "input[placeholder='Set %s']" property-name))
  (w/click (format "input[placeholder='Set %s']" property-name))
  (assert/assert-is-visible ".cp__select-results"))

(deftest tag-scoped-property-choices-test
  (let [tag "Device"
        property-name "device-type"
        scoped-choice "wired"
        global-choice "wireless"]
    (add-property property-name)
    (page/new-page tag)
    (page/convert-to-tag tag)
    (add-tag-property property-name)
    (add-choice property-name scoped-choice :scope-to-tag? true)
    (util/wait-timeout 100)
    (k/esc)
    (page/goto-page property-name)
    (add-choice property-name global-choice)
    (util/wait-timeout 100)
    (k/esc)
    (page/goto-page tag)
    ;; open tag properties
    (w/click (.first (w/-query "a.block-control")))
    (hide-choice-for-tag property-name global-choice tag)
    (util/wait-timeout 100)
    (k/esc)
    (page/new-page "scoped-choices-test")
    (b/new-block "Device item")
    (util/set-tag tag)
    (open-property-value-select property-name)
    (assert/assert-is-visible (loc/filter ".cp__select-results" :has-text scoped-choice))
    (assert/assert-have-count (loc/filter ".cp__select-results" :has-text global-choice) 0)))

(deftest tag-scoped-property-choices-isolated-test
  (let [tag-a "Device2"
        tag-b "Vehicle"
        property-name "device2-type"
        choice-a "wired2"
        choice-b "gas"]
    (add-property property-name)
    (page/new-page tag-a)
    (page/convert-to-tag tag-a)
    (add-tag-property property-name)
    (add-choice property-name choice-a :scope-to-tag? true)
    (util/wait-timeout 100)
    (k/esc)
    (page/new-page tag-b)
    (page/convert-to-tag tag-b)
    (add-tag-property property-name)
    (add-choice property-name choice-b :scope-to-tag? true)
    (util/wait-timeout 100)
    (k/esc)
    (page/new-page "scoped-choices-device2")
    (b/new-block "Device2 item")
    (util/set-tag tag-a)
    (open-property-value-select property-name)
    (assert/assert-is-visible (loc/filter ".cp__select-results" :has-text choice-a))
    (assert/assert-have-count (loc/filter ".cp__select-results" :has-text choice-b) 0)
    (k/esc)
    (page/new-page "scoped-choices-vehicle")
    (b/new-block "Vehicle item")
    (util/set-tag tag-b)
    (open-property-value-select property-name)
    (assert/assert-is-visible (loc/filter ".cp__select-results" :has-text choice-b))
    (assert/assert-have-count (loc/filter ".cp__select-results" :has-text choice-a) 0)))

(deftest tag-unscoped-property-choice-test
  (let [tag-a "Device3"
        tag-b "Vehicle3"
        property-name "device3-type"
        global-choice "shared3"]
    (add-property property-name)
    (page/new-page tag-a)
    (page/convert-to-tag tag-a)
    (add-tag-property property-name)
    (add-choice property-name global-choice :scope-to-tag? false)
    (util/wait-timeout 100)
    (k/esc)
    (page/new-page tag-b)
    (page/convert-to-tag tag-b)
    (add-tag-property property-name)
    (k/esc)
    (page/new-page "unscoped-choice-vehicle3")
    (b/new-block "Vehicle3 item")
    (util/set-tag tag-b)
    (open-property-value-select property-name)
    (assert/assert-is-visible (loc/filter ".cp__select-results" :has-text global-choice))))
