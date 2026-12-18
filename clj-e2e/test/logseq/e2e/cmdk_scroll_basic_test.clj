(ns logseq.e2e.cmdk-scroll-basic-test
  "E2E tests for Cmd+K scroll & highlight behavior."
  (:require
   [clojure.test :refer [deftest testing is use-fixtures]]
   [logseq.e2e.api :refer [ls-api-call!]]
   [logseq.e2e.assert :as assert]
   [logseq.e2e.fixtures :as fixtures]
   [logseq.e2e.keyboard :as k]
   [logseq.e2e.page :as p]
   [logseq.e2e.util :as util]
   [wally.main :as w])
  (:import (com.microsoft.playwright Locator Locator$GetByRoleOptions Page$GetByRoleOptions)
           (com.microsoft.playwright.options AriaRole)
           (java.util.regex Pattern)))

(use-fixtures :once fixtures/open-page)
(use-fixtures :each fixtures/new-logseq-page fixtures/validate-graph)

(def ^:private scroll-container ".cp__cmdk .cmdk-results-list")
(def ^:private kbd-highlight (str scroll-container " [data-kb-highlighted]"))
(def ^:private mouse-item (str scroll-container " .transition-colors.cursor-pointer"))
(def ^:private input ".cp__cmdk-search-input")

(defn- setup-search
  "Creates `n` pages with `prefix` and `suffix`, opens cmdk and types the `prefix`."
  ([prefix n] (setup-search prefix n ""))
  ([prefix n suffix]
   [prefix n suffix]
   (dotimes [i n] (p/new-page (str prefix i suffix)))
   (util/search prefix)
   (util/wait-timeout 500)))

(defn- simulate-mouse-move-into-results!
  "Dispatches a synthetic mousemove with non-zero movementX/Y on a result item.
   Playwright's CDP mouse.move does not populate movementX/Y, so we must
   construct the event in JS and patch those read-only fields."
  []
  (w/eval-js
   (str "(() => {
           const c = document.querySelector('" scroll-container "');
           if (!c) return;
           const items = c.querySelectorAll('.transition-colors');
           const target = items[2] || items[0] || c;
           const rect = target.getBoundingClientRect();
           const evt = new MouseEvent('mousemove', {
             bubbles: true, cancelable: true,
             clientX: rect.x + rect.width / 2,
             clientY: rect.y + rect.height / 2
           });
           Object.defineProperty(evt, 'movementX', {value: 5});
           Object.defineProperty(evt, 'movementY', {value: 3});
           target.dispatchEvent(evt);
         })()")))

(defn- selected-option
  "The one row marked selected (aria-selected) and the row the keyboard
   highlights, by id, and the input's active descendant."
  []
  (w/eval-js
   (str "(() => ({selected: [...document.querySelectorAll('" scroll-container " [role=option][aria-selected=true]')].map(e => e.id),
                  highlighted: document.querySelector('" kbd-highlight "')?.id ?? null,
                  active: document.querySelector('" input "').getAttribute('aria-activedescendant')}))()")))

(defn- assert-highlight-is-the-selected-option
  "Exactly one row is selected, the highlighted one, and the input names it
   as its active descendant. Returns its id."
  []
  (let [{:strs [selected highlighted active]} (selected-option)]
    (is (some? highlighted) "a row is highlighted")
    (is (= [highlighted] (vec selected)) "it alone is aria-selected")
    (is (= highlighted active) "the input's aria-activedescendant names it")
    highlighted))

(defn- kbd-highlight-in-viewport?
  "Returns true when the keyboard-highlighted element is fully within
   the visible scroll area.  Allows ±5 px tolerance for borders/padding."
  []
  (w/eval-js
   (str "(() => {
           const el = document.querySelector('" kbd-highlight "');
           if (!el) return false;
           const c  = document.querySelector('" scroll-container "');
           const cr = c.getBoundingClientRect();
           const er = el.getBoundingClientRect();
           return er.top >= cr.top - 5 && er.bottom <= cr.bottom + 5;
         })()")))

;; ---------------------------------------------------------------------------
;; Highlight mode switching
;;
;; Cycles  keyboard → mouse → keyboard → mouse  and verifies:
;;   • keyboard mode:  [data-kb-highlighted] = 1,  mouse-item count = 0
;;   • mouse    mode:  [data-kb-highlighted] = 0,  mouse-item count > 0
;; ---------------------------------------------------------------------------

(deftest cmdk-highlight-mode-switching
  (testing "keyboard & mouse highlight mode toggles correctly"
    (setup-search "cmdkhighlight" 8)

    (dotimes [_ 3] (k/arrow-down))
    (util/wait-timeout 100)
    (is (= 1 (util/count-elements kbd-highlight))
        "keyboard mode → keyboard-highlight = 1")
    (is (= 0 (util/count-elements mouse-item))
        "keyboard mode → mouse-mode items = 0")

    (simulate-mouse-move-into-results!)
    (util/wait-timeout 200)
    (is (= 0 (util/count-elements kbd-highlight))
        "mouse mode → keyboard-highlight = 0")
    (is (pos? (util/count-elements mouse-item))
        "mouse mode → mouse-mode items > 0")

    (k/arrow-down)
    (util/wait-timeout 100)
    (is (= 1 (util/count-elements kbd-highlight))
        "keyboard mode again → keyboard-highlight = 1")
    (is (= 0 (util/count-elements mouse-item))
        "keyboard mode again → mouse-mode items = 0")

    (simulate-mouse-move-into-results!)
    (util/wait-timeout 200)
    (is (= 0 (util/count-elements kbd-highlight))
        "mouse mode again → keyboard-highlight = 0")
    (is (pos? (util/count-elements mouse-item))
        "mouse mode again → mouse-mode items > 0")))

;; ---------------------------------------------------------------------------
;; Lazy-visible keyboard scroll verification
;;
;; Goal:
;;   Verify that keyboard navigation scrolls correctly through :nodes items
;;   that are wrapped in lazy-visible (always active for :nodes group).
;;   This exercises the data-item-index wrapper-div DOM query path in
;;   move-highlight, which finds the wrapper even when the inner list-item
;;   has not yet been mounted by IntersectionObserver.
;;
;; Layout:
;;   viewport_height = 65dvh × 720 px (Playwright default) = 468 px
;;   item_height ≈ 32 px,  group_header = 32 px
;;   Create (32) + nodes header (32) + 30 nodes items (30 × 32 = 960)
;;     = 1024 px total — significantly exceeds viewport
;;   Navigating 20 items → top ≈ 32 + 32 + 20×32 = 704 px
;;     → far below viewport bottom (468 px), deep into lazy territory
;; ---------------------------------------------------------------------------

(deftest cmdk-lazy-visible-keyboard-scroll
  (testing "keyboard navigation scrolls through lazy-visible :nodes items"
    (setup-search "cmdklazy" 30)

    ;; Expand :nodes group — sets :show :more.
    (k/arrow-down)
    (util/wait-timeout 100)
    (k/press "ControlOrMeta+ArrowDown")
    (util/wait-timeout 300)

    ;; Navigate down 20 steps — well past the viewport into lazy items.
    (k/press (vec (repeat 20 "ArrowDown")) {:delay 30})
    (util/wait-timeout 300)

    ;; Verify keyboard highlight exists.
    (is (= 1 (util/count-elements kbd-highlight))
        "keyboard highlight present after navigating through lazy items")

    ;; Verify the highlighted element is within the visible scroll area.
    (is (kbd-highlight-in-viewport?) "highlight is in viewport after navigating through lazy-visible items")

    ;; The input names that lazily mounted row as its active descendant.
    (assert-highlight-is-the-selected-option)))

;; ---------------------------------------------------------------------------
;; The highlight is the listbox's selection
;;
;; The results are the input's listbox: their groups named by their headers
;; (the header-less create group by its label), each row an option. ↓ ↑ move
;; the one selected option with the highlight, and the input's
;; aria-activedescendant with it.
;; ---------------------------------------------------------------------------

(defn- by-role-name
  ^Locator$GetByRoleOptions [^String name]
  (-> (Locator$GetByRoleOptions.) (.setName name) (.setExact true)))

(deftest cmdk-highlight-is-the-selected-option
  (testing "↓ ↑ move the listbox's one selected option, and the input's active descendant"
    (setup-search "cmdkoption" 3)
    (let [listbox (.getByRole (w/get-page) AriaRole/LISTBOX
                              (-> (Page$GetByRoleOptions.) (.setName "Search results") (.setExact true)))
          group (fn [name] (.getByRole ^Locator listbox AriaRole/GROUP (by-role-name name)))]

      (testing "the input is the combobox of the listbox"
        (.hasAttribute (assert/assert-that (w/-query input)) "role" "combobox")
        (.hasAttribute (assert/assert-that (w/-query input)) "aria-controls" (.getAttribute ^Locator listbox "id")))

      (testing "groups are named by their headers, the create group by its label"
        (assert/assert-is-visible
         (.getByRole ^Locator (group "Create") AriaRole/OPTION
                     (.setSelected (by-role-name "New page: cmdkoption") true)))
        ;; (not the last page made: the test is on it)
        (assert/assert-is-visible (.getByRole ^Locator (group "Nodes") AriaRole/OPTION
                                              (by-role-name "cmdkoption0"))))

      (let [first-row (assert-highlight-is-the-selected-option)]
        (k/arrow-down)
        (util/wait-timeout 100)
        (let [second-row (assert-highlight-is-the-selected-option)]
          (is (not= first-row second-row) "↓ moved it")
          (k/arrow-down)
          (util/wait-timeout 100)
          (let [third-row (assert-highlight-is-the-selected-option)]
            (is (not= second-row third-row) "↓ again moved it on")
            (k/arrow-up)
            (util/wait-timeout 100)
            (is (= second-row (assert-highlight-is-the-selected-option)) "↑ moved it back")
            (k/arrow-up)
            (util/wait-timeout 100)
            (is (= first-row (assert-highlight-is-the-selected-option)) "and back to the first")))))))

;; ---------------------------------------------------------------------------
;; The active descendant never names a row that isn't drawn
;;
;; Nodes rows are drawn lazily, as they scroll near. ↑ from the top wraps the
;; highlight to the far end of a long list, which the list doesn't scroll to
;; while those rows aren't drawn: the input's aria-activedescendant must then
;; be absent, not an id with nothing behind it. In every frame it is either
;; absent or names an option in the page that is aria-selected.
;; ---------------------------------------------------------------------------

(defn- start-active-descendant-sampler!
  "From the next frame on, notes in each frame the input's active
   descendant and whether it is absent or an option in the page marked
   selected."
  []
  (w/eval-js
   (str "(() => {
           const log = window.__activeFrames = [];
           window.__activeSampling = true;
           const loop = () => {
             const id = document.querySelector('" input "')?.getAttribute('aria-activedescendant') ?? null;
             const el = id && document.getElementById(id);
             log.push({id, ok: !id || (!!el && el.getAttribute('role') === 'option'
                                       && el.getAttribute('aria-selected') === 'true')});
             if (window.__activeSampling) requestAnimationFrame(loop);
           };
           requestAnimationFrame(loop);
         })()")))

(defn- stop-active-descendant-sampler!
  "The frames noted since `start-active-descendant-sampler!`."
  []
  (vec (w/eval-js "(() => { window.__activeSampling = false; return window.__activeFrames; })()")))

(deftest cmdk-active-descendant-never-names-an-undrawn-row
  (testing "↑ ↓ through the far end of a long, lazily drawn list: the active descendant is drawn and selected, or absent"
    (dotimes [i 80]
      (ls-api-call! :editor.createPage (str "cmdkfar" i) nil {:redirect false}))
    (util/search "cmdkfar")
    (let [listbox (.getByRole (w/get-page) AriaRole/LISTBOX
                              (-> (Page$GetByRoleOptions.) (.setName "Search results") (.setExact true)))
          option (fn [name]
                   (.getByRole ^Locator listbox AriaRole/OPTION
                               (if (instance? Pattern name)
                                 (.setName (Locator$GetByRoleOptions.) ^Pattern name)
                                 (by-role-name name))))]
      ;; nodes only, all 80 of them
      (w/click (option #"^Search only nodes"))
      (assert/assert-is-visible (option "cmdkfar0"))
      (k/press "ControlOrMeta+ArrowDown")
      (assert/assert-is-visible (.getByRole ^Locator listbox AriaRole/GROUP (by-role-name "Nodes")))
      (util/wait-timeout 500)
      (is (< (util/count-elements (str scroll-container " [role=option]")) 80)
          "the rows far down aren't drawn yet")

      (start-active-descendant-sampler!)
      ;; up past the top: the highlight wraps to the far end, rows not drawn
      (dotimes [_ 4]
        (k/arrow-up)
        (util/wait-timeout 150))
      (util/wait-timeout 1000)
      ;; and down again, past the end, back to the drawn top
      (dotimes [_ 6]
        (k/arrow-down)
        (util/wait-timeout 150))
      (util/wait-timeout 500)
      (let [frames (stop-active-descendant-sampler!)
            bad (remove #(get % "ok") frames)]
        (is (< 30 (count frames)) "frames were sampled")
        (is (zero? (count bad))
            (str (count bad) " frames named a missing or unselected option, e.g. "
                 (get (first bad) "id"))))

      (testing "back on a drawn row, the input names it again"
        (assert-highlight-is-the-selected-option)))))

;; ---------------------------------------------------------------------------
;; The app's shared row mute (ui.css) leaves the Omnibox alone
;;
;; Every other list and menu mutes the rows around the highlighted one with
;; a shared rule that sets `opacity` and `mix-blend-mode` on the row itself.
;; The Omnibox opts out of it on purpose (`data-row-mute="off"`): its rows
;; mute their own contents (cmdk.css), and the two must never stack. So the
;; rows themselves keep the un-muted values while one row is highlighted.
;; ---------------------------------------------------------------------------

(defn- option-row-styles
  "The computed opacity and mix-blend-mode of each option row of the
   Omnibox's list (the row element itself, not its contents), and whether
   it is the highlighted one."
  []
  (vec (w/eval-js
        (str "[...document.querySelectorAll('" scroll-container " [role=option]')].map(row => {
                const s = getComputedStyle(row);
                return {id: row.id, highlighted: row.hasAttribute('data-highlighted'),
                        opacity: s.opacity, blend: s.mixBlendMode};
              })"))))

(deftest cmdk-rows-are-not-muted-by-the-shared-rule
  (testing "with a row highlighted, the rows around it aren't muted by ui.css's shared row mute"
    (setup-search "cmdkmute" 6)
    (dotimes [_ 2] (k/arrow-down))
    (util/wait-timeout 300)
    (let [rows (option-row-styles)
          highlighted (filter #(get % "highlighted") rows)
          others (remove #(get % "highlighted") rows)]
      (is (= 1 (count highlighted)) "one row is highlighted")
      (is (<= 5 (count others)) "with several rows around it")
      (doseq [row others]
        (is (= {"opacity" "1" "blend" "normal"}
               (select-keys row ["opacity" "blend"]))
            (str "row " (get row "id") " isn't muted (no 80% opacity, no luminosity blend)"))))))
