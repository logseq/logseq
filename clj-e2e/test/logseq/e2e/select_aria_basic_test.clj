(ns logseq.e2e.select-aria-basic-test
  "The shared select's ARIA, and the keys in it and in Cmd K. Its input is
  the one combobox of its listbox and names the highlighted row (an option)
  as its active one only while it has focus; a row holds no control of its
  own, and a click on its check toggles it as a click on the row does. axe
  finds nothing in the open select, nor anything in open Cmd K but its
  footer's color contrast. ↑ ↓ ↵ and Esc do in a plain select and in Cmd K
  what they did."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest testing is use-fixtures]]
            [jsonista.core :as json]
            [logseq.e2e.api :refer [ls-api-call!]]
            [logseq.e2e.axe :as axe]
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

(def ^:private input ".cp__select-input")
(def ^:private rows ".cp__select-results a.menu-link")
(def ^:private highlighted (str rows ".chosen"))

(defn- suffix [] (string/join (take 6 (str (random-uuid)))))

(defn- open-extends-picker!
  "A new tag's Extends picker open on Root Tag, Person listed, no query typed."
  []
  (let [tag-name (str "aria-tag-" (suffix))]
    (ls-api-call! :editor.createTag "Person")
    (ls-api-call! :editor.createTag tag-name)
    (page/goto-page tag-name)
    (w/wait-for "div[data-testid='page title']")
    (util/wait-timeout 300)
    (let [extends-value (loc/filter ".property-value" :has-text "Root Tag")]
      (when-not (w/visible? extends-value)
        (.hover (w/-query "div[data-testid='page title']"))
        (w/click "div[data-testid='page title'] a.block-control"))
      (w/click extends-value))
    (w/wait-for (loc/filter rows :has-text "Person"))
    (util/wait-timeout 300)))

(defn- aria
  "The select's input and listbox as the ARIA tells them: the input's role,
  the row it names as active, whether it has focus, how many elements
  control its listbox, the listbox's role, and the focusable elements its
  options hold."
  []
  (w/eval-js
   "() => {
      const input = document.querySelector('.cp__select-input');
      const id = input.getAttribute('aria-controls');
      return JSON.stringify({
        role: input.getAttribute('role'),
        active: input.getAttribute('aria-activedescendant'),
        focused: document.activeElement === input,
        controllers: document.querySelectorAll('[aria-controls=\"' + id + '\"]').length,
        listbox: document.getElementById(id)?.getAttribute('role') ?? null,
        focusablesInOptions: document.querySelectorAll(
          '[role=option] :is(button, input, select, textarea, a[href], [tabindex], [contenteditable])').length});
    }"))

(defn- aria-map [] (json/read-value (aria) json/keyword-keys-object-mapper))

(defn- highlighted-id [] (.getAttribute (w/-query highlighted) "id"))

(deftest the-input-names-the-highlighted-row-only-while-focused
  (testing "the select's input is its listbox's one combobox; it names the highlighted row while it has focus, none once it hasn't, and again on focus"
    (open-extends-picker!)
    (let [{:keys [role active focused controllers listbox focusablesInOptions]} (aria-map)]
      (is (= "combobox" role))
      (is (true? focused) "the input has focus")
      (is (= 1 controllers) "one combobox controls the listbox")
      (is (= "listbox" listbox))
      (is (zero? focusablesInOptions) "an option holds nothing focusable")
      (is (= (highlighted-id) active) "the input names the highlighted row"))
    (k/arrow-down)
    (util/wait-timeout 100)
    (is (= "ac-1" (highlighted-id)))
    (is (= "ac-1" (:active (aria-map))) "↓: the input names the next row")
    (testing "focus on a row: the input names none"
      (w/eval-js "() => document.getElementById('ac-2').focus()")
      (util/wait-timeout 100)
      (let [{:keys [active focused]} (aria-map)]
        (is (false? focused))
        (is (nil? active) "no aria-activedescendant on the unfocused input")))
    (testing "focus back on the input: it names the highlighted row again"
      (w/eval-js "() => document.querySelector('.cp__select-input').focus()")
      (util/wait-timeout 100)
      (is (= "ac-1" (:active (aria-map)))))
    (testing "the input blurred: it names none"
      (w/eval-js "() => document.querySelector('.cp__select-input').blur()")
      (util/wait-timeout 100)
      (is (nil? (:active (aria-map))) "no aria-activedescendant on the unfocused input"))
    (w/eval-js "() => document.querySelector('.cp__select-input').focus()")
    (k/esc)))

(deftest a-click-on-the-check-toggles-its-row
  (testing "clicking a row's check (multi) picks the row, again unpicks it, as a click on the row does"
    (open-extends-picker!)
    (let [check #(.first (.locator (loc/filter rows :has-text %) "[data-state]"))
          ;; a row not listed (Root Tag while Person, its descendant, is
          ;; picked) isn't checked
          checked? #(let [c (check %)]
                      (and (pos? (.count c)) (= "checked" (.getAttribute c "data-state"))))]
      (w/click (check "Person"))
      (w/wait-for (loc/filter ".property-value" :has-text "Person"))
      (util/wait-timeout 300)
      (is (checked? "Person") "Person is checked")
      (is (not (checked? "Root Tag")) "Root Tag isn't")
      (is (w/visible? input) "the select stays open")
      (w/click (check "Person"))
      ;; its last parent gone, the tag extends Root Tag again, and the
      ;; select closes, as it did
      (w/wait-for (loc/filter ".property-value" :has-text "Root Tag"))
      (util/wait-timeout 300)
      (is (not (checked? "Person")) "clicked again, Person isn't checked")
      (is (w/visible? (loc/filter ".property-value" :has-text "Root Tag"))
          "the tag extends Root Tag again"))
    (when (w/visible? input) (k/esc))))

(deftest the-open-select-has-no-axe-violations
  (testing "axe finds nothing in the open Extends select: no control in an option, no unnamed one"
    (open-extends-picker!)
    (is (= [] (axe/violations ".cp__select")))
    (k/esc)))

(def ^:private cmdk-known-violations
  "In open Cmd K before the select had any ARIA: its footer's hints, half
  opaque, below the contrast axe asks for."
  #{"color-contrast"})

(deftest open-cmdk-has-no-new-axe-violations
  (testing "axe finds nothing in open Cmd K but its footer's contrast"
    (k/press "ControlOrMeta+k")
    (w/wait-for ".cp__cmdk-search-input")
    ;; empty, whatever query it last had
    (w/fill ".cp__cmdk-search-input" "")
    (util/wait-timeout 500)
    (is (= [] (remove (comp cmdk-known-violations :id) (axe/violations ".cp__cmdk"))))
    (k/esc)
    (w/wait-for-not-visible ".cp__cmdk")))

(deftest keys-in-a-plain-select
  (testing "a one-value node property's select: ↓ ↑ move the highlight, ↵ picks it and closes, Esc closes and keeps the value"
    (let [s (suffix)
          property (str "aria-mentor-" s)
          page-name (str "aria-intern-" s)
          title #(str % " " s)]
      (w/eval-js (str "async () => {
                         const ids = {};
                         await logseq.api.upsert_property('" property "', {type: 'node', cardinality: 'one'});
                         for (const n of ['Ada', 'Grace', 'Linus', 'Ken']) {
                           const p = await logseq.api.create_page(n + ' " s "', null, {redirect: false});
                           ids[n] = p.id;
                           const holder = await logseq.api.create_page('aria-holder-' + n + '-" s "', null, {redirect: false});
                           await logseq.api.upsert_block_property(holder.uuid, '" property "', p.id);
                         }
                         const intern = await logseq.api.create_page('" page-name "', null, {redirect: false});
                         await logseq.api.upsert_block_property(intern.uuid, '" property "', ids['Grace']);
                       }"))
      (page/goto-page page-name)
      (w/wait-for "div[data-testid='page title']")
      (util/wait-timeout 300)
      (w/click (loc/filter ".property-value" :has-text (title "Grace")))
      (w/wait-for (loc/filter rows :has-text (title "Linus")))
      (util/wait-timeout 300)
      (let [text #(.innerText (w/-query highlighted))
            first-row (text)]
        (k/arrow-down)
        (util/wait-timeout 100)
        (let [second-row (text)]
          (is (not= first-row second-row) "↓ moves the highlight to the next row")
          (k/arrow-down)
          (util/wait-timeout 100)
          (is (not= second-row (text)) "↓ again moves it on")
          (k/arrow-up)
          (util/wait-timeout 100)
          (is (= second-row (text)) "↑ moves it back")
          (k/enter)
          (w/wait-for-not-visible ".cp__select-results")
          (w/wait-for (loc/filter ".property-value" :has-text (string/trim second-row)))
          (is (w/visible? (loc/filter ".property-value" :has-text (string/trim second-row)))
              "↵ picks the highlighted row, and the select closes")))
      (w/click (loc/filter ".property-value" :has-text s))
      (w/wait-for input)
      (util/wait-timeout 300)
      (k/esc)
      (w/wait-for-not-visible ".cp__select-results")
      (is (not (w/visible? input)) "Esc closes the select"))))

(deftest keys-in-cmdk
  (testing "Cmd K: ↓ ↑ move the highlight, ↵ opens the highlighted page; Esc clears the query, then closes"
    (let [s (suffix)
          highlighted-row "[data-cmdk-item][data-highlighted]"
          text #(string/trim (.innerText (w/-query highlighted-row)))]
      (w/eval-js (str "async () => {
                         for (const n of ['alpha', 'beta', 'gamma'])
                           await logseq.api.create_page('kbd ' + n + ' " s "', null, {redirect: false});
                       }"))
      (util/search (str "kbd " s))
      (w/wait-for (.first (loc/filter "[data-cmdk-item]" :has-text (str "kbd gamma " s))))
      (util/wait-timeout 500)
      (let [first-row (text)]
        (k/arrow-down)
        (util/wait-timeout 150)
        (let [second-row (text)]
          (is (not= first-row second-row) "↓ moves the highlight to the next row")
          (k/arrow-up)
          (util/wait-timeout 150)
          (is (= first-row (text)) "↑ moves it back")
          (k/arrow-down)
          (util/wait-timeout 150)
          (is (string/starts-with? second-row "kbd ") "the next row is one of the pages")
          (k/enter)
          (w/wait-for-not-visible ".cp__cmdk")
          (w/wait-for (loc/filter "div[data-testid='page title']" :has-text second-row))
          (is (w/visible? (loc/filter "div[data-testid='page title']" :has-text second-row))
              "↵ opens the highlighted page")))
      (k/press "ControlOrMeta+k")
      (w/wait-for ".cp__cmdk-search-input")
      (util/wait-timeout 300)
      (is (= (str "kbd " s) (.inputValue (w/-query ".cp__cmdk-search-input"))) "Cmd K opens on the last query")
      (k/esc)
      (util/wait-timeout 300)
      (is (= "" (.inputValue (w/-query ".cp__cmdk-search-input"))) "Esc clears the query")
      (k/esc)
      (w/wait-for-not-visible ".cp__cmdk")
      (is (not (w/visible? ".cp__cmdk")) "Esc again closes Cmd K"))))
