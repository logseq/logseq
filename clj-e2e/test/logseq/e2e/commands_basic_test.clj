(ns logseq.e2e.commands-basic-test
  (:require
   [clojure.string :as string]
   [clojure.test :refer [deftest testing is use-fixtures]]
   [jsonista.core :as json]
   [logseq.e2e.api :refer [ls-api-call!]]
   [logseq.e2e.assert :as assert]
   [logseq.e2e.block :as b]
   [logseq.e2e.fixtures :as fixtures]
   [logseq.e2e.keyboard :as k]
   [logseq.e2e.locator :as loc]
   [logseq.e2e.util :as util]
   [wally.main :as w]))

(use-fixtures :once fixtures/open-page)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph)

(def ^:private date-picker-day-selector
  ".ui__calendar [role='gridcell'] button, .ui__calendar button[role='gridcell']")

(defn- opaque-color?
  [color]
  (boolean
   (and (string? color)
        (not (re-find #"(?i)^(transparent|rgba\(\s*0\s*,\s*0\s*,\s*0\s*,\s*0(?:\.0+)?\s*\))$" color)))))

(defn- focused-date-picker-day
  []
  (json/read-value
   (w/eval-js
    (format
     "(() => {
       const active = document.activeElement;
       const dayButton = active?.closest?.(%s);
       const cs = dayButton ? getComputedStyle(dayButton) : null;
       return JSON.stringify({
         focused: !!dayButton,
         text: dayButton?.textContent ?? null,
         label: dayButton?.getAttribute('aria-label') ?? dayButton?.textContent ?? null,
         bg: cs?.backgroundColor ?? null
       });
     })()"
     (json/write-value-as-string date-picker-day-selector)))
   json/keyword-keys-object-mapper))

(defn- assert-date-picker-keyboard-navigation
  [command]
  (b/new-block (str command " keyboard test"))
  (util/input-command command)
  (w/wait-for date-picker-day-selector)
  (let [initial (focused-date-picker-day)]
    (is (:focused initial)
        (str command " should focus a calendar day when opened."))
    (is (opaque-color? (:bg initial))
        (str command " should highlight the focused calendar day when opened."))
    (k/arrow-right)
    (let [right (focused-date-picker-day)]
      (is (:focused right)
          (str command " should keep calendar focus after ArrowRight."))
      (is (not= (:label initial) (:label right))
          (str command " should move focused date with ArrowRight."))
      (is (opaque-color? (:bg right))
          (str command " should keep the highlight on the focused day after ArrowRight."))
      (k/arrow-left)
      (let [back (focused-date-picker-day)]
        (is (= (:label initial) (:label back))
            (str command " should move focused date back with ArrowLeft."))
        (is (opaque-color? (:bg back))
            (str command " should keep the highlight on the focused day after ArrowLeft."))))
    (k/arrow-down)
    (let [down (focused-date-picker-day)]
      (is (:focused down)
          (str command " should keep calendar focus after ArrowDown."))
      (is (not= (:label initial) (:label down))
          (str command " should move focused date with ArrowDown."))
      (k/arrow-up)
      (is (= (:label initial) (:label (focused-date-picker-day)))
          (str command " should move focused date back with ArrowUp.")))
    (k/enter)
    (if (= command "date picker")
      (w/wait-for-not-visible ".ui__calendar")
      (assert/assert-is-visible ".ui__calendar"))))

(deftest command-trigger-test
  (testing "/command trigger popup"
    (b/new-block "b2")
    (util/press-seq " /")
    (w/wait-for "a.menu-link.chosen:has-text('Node reference')")
    (k/backspace)
    (w/wait-for-not-visible ".ui__popover-content")))

(deftest slash-command-forward-delete-test
  (b/new-block "x ")
  (util/move-cursor-to-start)
  (util/press-seq "/")
  (w/wait-for ".cp__commands-slash")
  (k/delete)
  (is (= "/ " (util/get-edit-content)))
  (w/wait-for-not-visible ".cp__commands-slash")
  (let [editor-id (.getAttribute (util/get-editor) "id")]
    (k/enter)
    (w/wait-for (str util/editor-q ":not(#" editor-id ")"))
    (is (= "" (util/get-edit-content)))))

(deftest youtube-timestamp-without-player-test
  (let [command "a.menu-link.chosen:has-text('Embed YouTube timestamp')"
        selection "() => [document.activeElement.selectionStart, document.activeElement.selectionEnd]"]
    (b/new-block "Project notes after")
    (util/move-cursor-to-end)
    (dotimes [_ (count " after")]
      (k/arrow-left))
    (util/press-seq " /youtube timestamp" {:delay 20})
    (w/wait-for command)
    (let [caret (w/eval-js selection)]
      (k/enter)
      (w/wait-for-not-visible command)
      (is (= "Project notes /youtube timestamp after" (util/get-edit-content)))
      (is (= caret (w/eval-js selection)))
      (assert/assert-is-visible (w/get-by-text "YouTube player isn't ready yet.")))))

(deftest slash-command-group-headings-test
  (testing "unfiltered slash popup shows section headings"
    (b/new-block "slash-headings")
    (util/press-seq " /")
    (w/wait-for "a.menu-link.chosen:has-text('Node reference')")
    (assert/assert-is-visible ".ui__ac-group-name:has-text('BASIC')")
    (assert/assert-is-visible ".ui__ac-group-name:has-text('FORMAT')")
    (assert/assert-is-visible ".ui__ac-group-name:has-text('Heading')")
    (assert/assert-is-hidden "a.menu-link:has-text('Clear heading')"))
  (testing "typed slash filter keeps matching section headings"
    (util/press-seq "node" {:delay 20})
    (w/wait-for "a.menu-link:has-text('Node reference')")
    (assert/assert-is-visible ".ui__ac-group-name:has-text('BASIC')")))

(defn- chosen-slash-command-visibility
  []
  (json/read-value
   (w/eval-js
    "(() => {
       const container = document.getElementById('ui__ac-inner');
       const chosen = document.querySelector('a.menu-link.chosen');
       if (!container || !chosen) {
         return JSON.stringify({visible: false, chosenText: null, scrollTop: 0});
       }
       const c = container.getBoundingClientRect();
       const e = chosen.getBoundingClientRect();
       return JSON.stringify({
         visible: e.top >= c.top - 1 && e.bottom <= c.bottom + 1,
         chosenText: (chosen.textContent || '').trim(),
         scrollTop: container.scrollTop
       });
     })()")
   json/keyword-keys-object-mapper))

(deftest slash-command-arrow-scroll-test
  (testing "arrow down/up keeps the chosen slash command in view"
    (b/new-block "slash-scroll")
    (util/press-seq " /")
    (w/wait-for "a.menu-link.chosen:has-text('Node reference')")
    (dotimes [_ 20]
      (k/arrow-down))
    (let [after-down (chosen-slash-command-visibility)]
      (is (seq (:chosenText after-down))
          "arrow down should keep a slash command chosen")
      (is (not= "Node reference" (:chosenText after-down))
          "arrow down should move slash-command focus past the first item")
      (is (true? (:visible after-down))
          "chosen slash command should stay visible after arrow down")
      (is (pos? (:scrollTop after-down))
          "slash-command list should auto-scroll when focus moves out of view"))
    (dotimes [_ 20]
      (k/arrow-up))
    (w/wait-for "a.menu-link.chosen:has-text('Node reference')")
    (let [after-up (chosen-slash-command-visibility)]
      (is (true? (:visible after-up))
          "chosen slash command should stay visible after arrow up")
      (is (zero? (:scrollTop after-up))
          "slash-command list should scroll back when focus returns to the top"))))

(deftest page-reference-test
  (testing "Page reference"
    (b/new-blocks ["b1" ""])
    (util/input-command "Node reference")
    (util/press-seq "Another page")
    (k/enter)
    (is (= "[[Another page]]" (util/get-edit-content)))
    (util/exit-edit)
    (is (= "Another page" (util/get-text "a.page-ref")))))

(deftest block-reference-test
  (testing "Block reference"
    (b/new-blocks ["block test" ""])
    (util/input-command "Node reference")
    (util/press-seq "block test")
    (util/wait-timeout 300)
    (k/enter)
    (is (string/includes? (util/get-edit-content) "[["))
    (util/exit-edit)
    (is (= "block test" (util/get-text "a.page-ref")))))

(defn- assert-command-input-arrow-navigation
  [command url expected-edit-content]
  (b/new-block "")
  (util/input-command command)
  (w/wait-for "[data-editor-popup-ref='input'] input")
  (util/press-seq url)
  (k/arrow-left)
  (util/press-seq "$")
  (k/arrow-right)
  (util/press-seq "1")
  (k/tab)
  (util/press-seq "Price 5")
  (k/arrow-left)
  (util/press-seq "$")
  (k/arrow-right)
  (util/press-seq "0")
  (k/enter)
  (is (= expected-edit-content (util/get-edit-content))))

(deftest link-test
  (testing "/link"
    (let [add-logseq-link (fn []
                            (util/press-seq "https://logseq.com")
                            (k/tab)
                            (util/press-seq "Logseq")
                            (k/tab)
                            (k/enter))]
      (b/new-block "")
      (util/input-command "link")
      (add-logseq-link)
      (is (= "[Logseq](https://logseq.com)" (util/get-edit-content)))
      (util/press-seq " some content ")
      (util/input-command "link")
      (add-logseq-link)
      (is (= (str "[Logseq](https://logseq.com)"
                  " some content "
                  "[Logseq](https://logseq.com)") (util/get-edit-content))))))

(deftest link-arrow-navigation-test
  (testing "/link ArrowLeft/ArrowRight stay in the command inputs"
    (assert-command-input-arrow-navigation
     "link"
     "https://logseq.com/a"
     "[Price $50](https://logseq.com/$a1)")))

(deftest link-image-test
  (testing "/image link"
    (b/new-block "")
    (util/input-command "image link")
    (util/press-seq "https://logseq.com/test.png")
    (k/tab)
    (util/press-seq "Logseq")
    (k/tab)
    (k/enter)
    (is (= "![Logseq](https://logseq.com/test.png)" (util/get-edit-content)))))

(deftest image-link-arrow-navigation-test
  (testing "/image link ArrowLeft/ArrowRight stay in the command inputs"
    (assert-command-input-arrow-navigation
     "image link"
     "https://logseq.com/test.png?v=a"
     "![Price $50](https://logseq.com/test.png?v=$a1)")))

(deftest underline-test
  (testing "/underline"
    (b/new-block "")
    (util/input-command "underline")
    (is (= "<ins></ins>" (util/get-edit-content)))
    (util/press-seq "test")
    (is (= "<ins>test</ins>" (util/get-edit-content)))
    (util/move-cursor-to-end)))

(deftest code-block-test
  (testing "/code block"
    (b/new-block "")
    (util/input-command "code block")
    (w/wait-for ".CodeMirror")
    (util/wait-timeout 100)
    ;; create another block
    (k/shift+enter)
    (assert/assert-is-hidden ".ls-page-blocks .block-tags")))

(deftest typed-block-command-preserves-source-test
  (doseq [command ["code block" "calculator"]]
    (testing command
      (fixtures/create-page)
      (b/new-block "alpha beta")
      (let [source-uuid (get (ls-api-call! :editor.getCurrentBlock) "uuid")]
        (util/input-command command)
        (w/wait-for "div[data-node-type='code']")
        (let [source (ls-api-call! :editor.getBlock source-uuid)
              inserted (ls-api-call! :editor.getNextSiblingBlock source-uuid)]
          (is (= "alpha beta" (get source "content")))
          (is (= "" (get inserted "content")))
          (is (= (get source "parentId") (get inserted "parentId"))))))))

(deftest math-block-test
  (testing "/math block"
    (b/new-block "")
    (util/input-command "math block")
    (util/press-seq "1 + 2 = 3")
    (util/exit-edit)
    (w/wait-for ".katex")
    (assert/assert-is-hidden ".ls-page-blocks .block-tags")))

(deftest quote-test
  (testing "/quote"
    (b/new-block "")
    (util/input-command "quote")
    (w/wait-for "div[data-node-type='quote']")
    (assert/assert-is-hidden ".ls-page-blocks .block-tags")))

(deftest quote-heading-test
  (testing "quote headings render consistently"
    (b/new-block "Property quote heading")
    (util/input-command "quote")
    (util/input-command "h1")
    (util/exit-edit)
    (b/new-block "# Markdown quote heading")
    (util/input-command "quote")
    (util/exit-edit)
    (assert/assert-is-visible
     "div[data-node-type='quote']:has(h1.block-title-wrap.as-heading:has-text('Property quote heading'))")
    (assert/assert-is-visible
     "div[data-node-type='quote']:has(h1.block-title-wrap.as-heading:has-text('Markdown quote heading'))")
    (b/jump-to-block "Markdown quote heading")
    (assert/assert-editor-mode)
    (is (= "Markdown quote heading" (util/get-edit-content)))
    (util/exit-edit)
    (b/new-block "Plain quote")
    (util/input-command "quote")
    (util/exit-edit)
    (assert/assert-is-visible
     "div[data-node-type='quote']:has(span.block-title-wrap:has-text('Plain quote'))")))

(deftest headings-test
  (testing "/heading"
    (dotimes [i 6]
      (let [heading (str "h" (inc i))
            text (str heading " test ")]
        (b/new-block text)
        (util/input-command heading)
        (is (= text (util/get-edit-content)))
        (util/exit-edit)
        (w/wait-for heading)))))

(deftest heading-enter-before-keyup-test
  (b/new-block "Fast heading ")
  (util/press-seq "/h")
  (w/wait-for "a.menu-link.chosen:has-text('Heading 1')")
  (let [keyboard (.keyboard (w/get-page))]
    (.down keyboard "3")
    (try
      (k/enter)
      (finally
        (.up keyboard "3"))))
  (is (= "Fast heading " (util/get-edit-content)))
  (util/exit-edit)
  (assert/assert-is-visible "h3.block-title-wrap.as-heading:has-text('Fast heading')"))

(deftest clear-heading-test
  (testing "/clear heading"
    (b/new-block "clear heading test")
    (util/input-command "h1")
    (util/press-seq " /")
    (w/wait-for "a.menu-link:has-text('Clear heading')")
    (w/click "a.menu-link:has-text('Clear heading')")
    (util/press-seq " /")
    (w/wait-for ".ui__popover-content")
    (assert/assert-is-hidden "a.menu-link:has-text('Clear heading')")
    (k/backspace)
    (util/exit-edit)
    (assert/assert-is-hidden "h1.block-title-wrap.as-heading:has-text('clear heading test')")
    (assert/assert-is-visible "span.block-title-wrap:has-text('clear heading test')")
    ;; Clear heading is only offered on blocks that already have a heading
    (b/new-block "normal block")
    (util/press-seq " /clear")
    (w/wait-for ".ui__popover-content")
    (assert/assert-is-hidden "a.menu-link:has-text('Clear heading')")
    (assert/assert-is-visible "a.menu-link:has-text('No matched commands')")))

(deftest status-test
  (testing "task status commands"
    (let [status->icon {"Doing" "InProgress50"
                        "In review" "InReview"
                        "Canceled" "Cancelled"}]
      (doseq [status ["Backlog" "Todo" "Doing" "In review" "Done" "Canceled"]]
        (let [text (str status " test ")]
          (b/new-block text)
          (util/input-command status)
          (is (= text (util/get-edit-content)))
          (util/exit-edit)
          (k/esc)
          (w/wait-for (str ".ls-icon-" (get status->icon status status))))))))

(deftest priority-test
  (testing "task priority commands"
    (let [priority->icon {"No priority" "line-dashed"}]
      (doseq [priority ["No priority" "Low" "Medium" "High" "Urgent"]]
        (let [text (str priority " test ")]
          (b/new-block text)
          (util/input-command priority)
          (is (= text (util/get-edit-content)))
          (util/exit-edit)
          (w/wait-for (str ".ls-icon-" (get priority->icon priority
                                            (str "priorityLvl" priority)))))))))

(deftest scheduled-deadline-test
  (testing "task scheduled and deadline commands"
    (doseq [command ["Scheduled" "Deadline"]]
      (fixtures/create-page)
      (let [text (str command " test ")]
        (b/new-block text)
        (util/input-command command)
        (w/wait-for date-picker-day-selector)
        (k/enter)
        (assert/assert-editor-mode)
        (util/exit-edit)
        (is (= command (util/get-text ".property-k")))
        (is (= "Today" (util/get-text ".ls-datetime a.page-ref")))))))

(deftest date-command-keyboard-navigation-test
  (testing "date commands focus the calendar and support keyboard navigation"
    (doseq [command ["date picker" "Scheduled" "Deadline"]]
      (fixtures/create-page)
      (assert-date-picker-keyboard-navigation command))))

(deftest date-picker-month-select-test
  (testing "date picker month dropdown changes the visible month and closes"
    (b/new-block "date picker month select test")
    (util/input-command "date picker")
    (w/wait-for date-picker-day-selector)
    (w/wait-for ".ls-date-month-select")
    (let [current (string/trim (util/get-text ".ls-date-month-select"))
          target (if (= current "August") "March" "August")]
      (w/click ".ls-date-month-select")
      (w/wait-for ".ls-date-month-option")
      (w/click (format ".ls-date-month-option:has-text('%s')" target))
      (w/wait-for-not-visible "[role='menu']")
      (is (= target (string/trim (util/get-text ".ls-date-month-select")))
          "Month trigger should show the selected month.")
      (is (string/includes? (util/get-text ".ui__calendar") target)
          "Calendar caption should switch to the selected month."))))

(defn- chosen-slash-label
  []
  (string/trim (or (util/get-text "a.menu-link.chosen") "")))

(defn- type-slash-query
  [query]
  (util/press-seq (str "/" query) {:delay 20})
  (w/wait-for "a.menu-link.chosen")
  (chosen-slash-label))

;; TODO: java "MMMM d, yyyy" vs js "MMM do, yyyy"
(deftest date-time-test
  (testing "date time commands"
    (util/input-command "today")
    (let [text (util/get-edit-content)]
      (is (and (string/starts-with? text "[[")
               (string/ends-with? text "]]"))))
    (b/new-block "")
    (util/input-command "yesterday")
    (let [text (util/get-edit-content)]
      (is (and (string/starts-with? text "[[")
               (string/ends-with? text "]]"))))
    (b/new-block "")
    (util/input-command "tomorrow")
    (let [text (util/get-edit-content)]
      (is (and (string/starts-with? text "[[")
               (string/ends-with? text "]]"))))
    (b/new-block "")
    (util/input-command "date picker")
    (w/wait-for date-picker-day-selector)))

(deftest time-slash-command-inserts-current-time-test
  (testing "/time + Enter inserts the current time, not a journal page ref"
    (b/new-block "")
    (type-slash-query "time")
    (w/wait-for "a.menu-link.chosen:has-text('Current time')")
    (is (string/includes? (string/lower-case (chosen-slash-label)) "current time")
        (str "/time should highlight Current time, got: " (pr-str (chosen-slash-label))))
    (k/enter)
    (w/wait-for-not-visible ".ui__popover-content")
    (let [text (string/trim (or (util/get-edit-content) ""))]
      (is (re-matches #"\d{1,2}[:.]\d{2}" text)
          (str "inserted text should be a clock time, got: " (pr-str text)))
      (is (not (string/includes? text "[["))
          "inserted text should not be a journal page ref")))
  (testing "/date still prefers Date picker"
    (b/new-block "")
    (type-slash-query "date")
    (w/wait-for "a.menu-link.chosen:has-text('Date picker')")
    (is (string/includes? (string/lower-case (chosen-slash-label)) "date picker")
        (str "/date should highlight Date picker, got: " (pr-str (chosen-slash-label))))
    (k/esc))
  (testing "/day still prefers Today or Yesterday"
    (b/new-block "")
    (type-slash-query "day")
    (w/wait-for "a.menu-link.chosen:has-text('Today'), a.menu-link.chosen:has-text('Yesterday')")
    (let [chosen (string/lower-case (chosen-slash-label))]
      (is (or (string/includes? chosen "today")
              (string/includes? chosen "yesterday"))
          (str "/day should highlight Today or Yesterday, got: " (pr-str chosen))))
    (k/esc)))

(deftest number-list-test
  (testing "number list commands"
    (util/input-command "number list")
    (b/new-blocks ["a" "b" "c"])
    (assert/assert-have-count "span.typed-list" 3)
    (is (= ["1." "2." "3."] (w/all-text-contents "span.typed-list")))
    ;; double `enter` convert the next block to bullet block
    (k/enter)
    (assert/assert-have-count "span.typed-list" 4)
    (-> (w/-query (str util/editor-q ":focus"))
        assert/assert-that
        (.hasValue ""))
    (k/enter)
    (assert/assert-have-count "span.typed-list" 3)
    (is (= ["1." "2." "3."] (w/all-text-contents "span.typed-list")))))

(deftest number-children-test
  (testing "number children commands"
    (b/new-blocks ["a" "a1" "a2" "a3" "b"])
    (k/arrow-up)
    (w/wait-for "textarea:text('a3')")
    (util/repeat-keyboard 3 "Shift+ArrowUp")
    (k/tab)
    (b/jump-to-block "a")
    (util/input-command "number children")
    (assert/assert-have-count "span.typed-list" 3)
    (is (= ["1." "2." "3."] (w/all-text-contents "span.typed-list")))))

(deftest query-test
  (testing "query"
    (b/new-blocks ["[[foo]] block" "[[foo]] another" ""])
    (util/input-command "query")
    (let [btn (util/-query-last "button:text('filter')")]
      (w/click btn)
      (util/input "page reference")
      (w/click "a.menu-link:has-text('page reference')")
      (w/click (first (w/query "a.menu-link:has-text('foo')")))
      (assert/assert-is-visible "div:text('Live query (2)')"))))

(deftest query-view-membership-updates-live
  (testing "a mounted query view inserts and removes matching rows"
    (let [tag "live-query-membership"
          candidate-title "query membership candidate"]
      (b/new-blocks [(format "[[%s]] query seed" tag)
                     candidate-title
                     ""])
      (let [candidate-uuid (.getAttribute
                            (.first
                             (w/-query
                              (format ".ls-block[data-block-title='%s']"
                                      candidate-title)))
                            "blockid")
            candidate-row (format ".custom-query-results :text('%s')"
                                  candidate-title)]
        (is (string? candidate-uuid))
        (util/input-command "query")
        (w/click (util/-query-last "button:text('filter')"))
        (util/input "page reference")
        (w/click "a.menu-link:has-text('page reference')")
        (w/click (first (w/query (format "a.menu-link:has-text('%s')" tag))))
        (w/wait-for "div:text('Live query (1)')")

        (ls-api-call! :editor.updateBlock
                      candidate-uuid
                      (format "[[%s]] %s" tag candidate-title))
        (w/wait-for "div:text('Live query (2)')")
        (w/wait-for candidate-row)

        (ls-api-call! :editor.updateBlock candidate-uuid candidate-title)
        (w/wait-for "div:text('Live query (1)')")
        (w/wait-for-not-visible candidate-row)))))

(deftest advanced-query-test
  (testing "query"
    (b/new-blocks ["[[bar]] block" "[[bar]] another" ""])
    (util/input-command "advanced query")
    (w/click ".ls-query-setting")
    (w/click (.first (w/-query "pre.CodeMirror-line")))
    (util/input "{:query [:find (pull ?b [*])
:where [?b :block/refs ?r]
[?r :block/title \"bar\"]]}")
    (k/esc)
    (is (some? (w/find-one-by-text "div" "Live query (2)")))))

(deftest calculator-test
  (testing "calculator"
    (b/new-block "")
    (util/input-command "calculator")
    ;; util/input fills the focused element: wait until CodeMirror has the focus,
    ;; or the text goes to the block's textarea the calculator replaces
    (w/wait-for ".CodeMirror-focused")
    (util/input "1 + 2")
    (w/wait-for "div.extensions__code-calc-output-line")
    (is (= "3" (util/get-text "div.extensions__code-calc-output-line")))
    (assert/assert-is-hidden ".ls-page-blocks .block-tags")))

(deftest template-test
  (testing "template"
    (b/new-block "template 1")
    (util/set-tag "Template" :hidden? true)
    (b/new-blocks ["block 1" "block 2" "block 3" "test"])
    (k/arrow-up)
    (w/wait-for "textarea:text('block 3')")
    (util/repeat-keyboard 3 "Shift+ArrowUp")
    (k/tab)
    (b/jump-to-block "test")
    (util/input-command "template")
    (util/input "template 1")
    (w/wait-for "a.menu-link.chosen:has-text('template 1')")
    (k/enter)
    (doseq [text ["block 1" "block 2" "block 3"]]
      (assert/assert-have-count
       (loc/or (format ".ls-block .block-title-wrap:text('%s')" text)
               (format ".ls-block textarea:text('%s')" text))
       2))))

(deftest embed-html-test
  (testing "embed html"
    (b/new-block "")
    (util/input-command "embed html")
    (util/press-seq "<div id=\"embed-test\">test</div>")
    (util/exit-edit)
    (is (= "test" (util/get-text "#embed-test")))))

(deftest embed-video-test
  (testing "embed video"
    (b/new-block "")
    (util/input-command "embed video")
    (util/press-seq "https://www.youtube.com/watch?v=7xTGNNLPyMI")
    (util/exit-edit)
    (w/wait-for "iframe")))

(deftest embed-tweet-test
  (testing "embed tweet"
    (b/new-block "")
    (util/input-command "embed tweet")
    (util/press-seq "https://x.com/logseq/status/1784914564083314839")
    (util/exit-edit)
    (w/wait-for "iframe")))

(deftest cloze-test
  (testing "cloze"
    (b/new-block "")
    (util/input-command "cloze")
    (util/press-seq "hidden answer")
    (util/exit-edit)
    (w/click "span.cloze")
    (w/wait-for "span.cloze-revealed")))
