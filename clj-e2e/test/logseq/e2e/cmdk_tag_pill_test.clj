(ns logseq.e2e.cmdk-tag-pill-test
  "E2E tests for `#tag` pills in the Omnibox (cmdk): the tag picker, the
  \"Did you mean\" row, and creating a tagged page from the search input."
  (:require
   [clojure.test :refer [deftest testing is use-fixtures]]
   [jsonista.core :as json]
   [logseq.e2e.api :refer [ls-api-call!]]
   [logseq.e2e.assert :as assert]
   [logseq.e2e.fixtures :as fixtures]
   [logseq.e2e.keyboard :as k]
   [logseq.e2e.locator :as loc]
   [logseq.e2e.page :as page]
   [logseq.e2e.settings :as settings]
   [logseq.e2e.util :as util]
   [wally.main :as w])
  (:import (com.microsoft.playwright Locator Locator$GetByRoleOptions Locator$GetByTextOptions
                                     Page$EmulateMediaOptions Page$GetByRoleOptions Page$ScreenshotOptions
                                     Route$FulfillOptions)
           (com.microsoft.playwright.options AriaRole ReducedMotion)
           (java.io ByteArrayInputStream)
           (java.util.function Consumer)
           (java.util.regex Pattern)
           (javax.imageio ImageIO)))

(use-fixtures :once fixtures/open-page)
(use-fixtures :each fixtures/new-logseq-page fixtures/validate-graph)

(def ^:private input ".cp__cmdk-search-input")
(def ^:private picker "[data-cmdk-tag-picker]")
(def ^:private picker-chosen (str picker " [role=option][aria-selected=true]"))
(def ^:private typing-pill ".cp__cmdk-tag-layer .cp__cmdk-tag.is-typing")
(def ^:private tag-pill ".cp__cmdk-tag-layer .cp__cmdk-tag.is-tag")
(def ^:private new-tag-pill ".cp__cmdk-tag-layer .cp__cmdk-tag.is-new")
(def ^:private highlighted-row "[data-cmdk-item][data-highlighted]")
(def ^:private create-dialog "div[role='dialog'].ls-dialog-cmdk")

(defn- picker-gone!
  "The picker closed and its copy faded out where it was: until then a ↵
  is still the picker's (it runs no Omnibox row in the keystroke that
  closes it, nor while it's to be seen)."
  []
  (w/wait-for-not-visible picker)
  (assert/assert-have-count "[data-cmdk-tag-picker-exit]" 0))

(defn- results-listbox
  "The Omnibox's own list (not the picker's), the input's listbox."
  ^Locator []
  (.getByRole (w/get-page) AriaRole/LISTBOX
              (-> (Page$GetByRoleOptions.) (.setName "Search results") (.setExact true))))

(defn- option
  "A row of the Omnibox's own list (not the picker's) by its accessible
  name: a string, matched exactly, or a regex. With `:selected? true`, only
  while it is the highlighted row."
  (^Locator [name] (option name nil))
  (^Locator [name {:keys [selected?]}]
   (let [opts (Locator$GetByRoleOptions.)]
     (if (instance? Pattern name)
       (.setName opts ^Pattern name)
       (-> opts (.setName ^String name) (.setExact true)))
     (when selected? (.setSelected opts true))
     (.getByRole (results-listbox) AriaRole/OPTION opts))))

(defn- assert-row-tags
  "Row `row` (a selector or locator) shows the tags `text` after its name,
  grey and with no em dash before them, as Nodes rows do."
  [row text]
  (let [row (if (string? row) (w/-query row) row)]
    (.hasText (assert/assert-that (.locator row ".page-tag-suffix")) text)
    (.containsText (.not (assert/assert-that (.locator row ".cp__cmdk-item-main-text"))) "—")))

(defn- create-dialog-title
  "The page title in the dialog the Omnibox morphs into after creating a page."
  [title]
  (.getByText (w/-query (str create-dialog " div[data-testid='page title']"))
              title
              (.setExact (Locator$GetByTextOptions.) true)))

(defn- ensure-tag!
  "Create tag `tag-name` through the plugin API unless it exists. Tests in a
  namespace share one graph, and clojure.test runs them in no fixed order."
  [tag-name]
  (when-not (ls-api-call! :editor.getTag tag-name)
    (ls-api-call! :editor.createTag tag-name)))

(defn- open-omnibox!
  []
  (util/search "")
  (assert/assert-is-visible input))

(defn- close-omnibox!
  "Esc clears the input first, then closes."
  []
  (dotimes [_ 3]
    (when (w/visible? input) (k/esc))))

(defn- type-in-omnibox!
  "Type `text` key by key. The picker opens on a typed `#` (an `insertText`
  input event whose data is \"#\"); `w/fill` / `util/search` insert the whole
  string at once and never open it."
  [text]
  (.focus (w/-query input))
  (util/press-seq text {:delay 20}))

(defn- assert-input-value
  "Retries until the Omnibox input's value is `expected`."
  [^String expected]
  (.hasValue (assert/assert-that (w/-query input)) expected))

(defn- tag-object-titles
  "Titles of the nodes tagged with `tag-name`."
  [tag-name]
  (set (map #(get % "title") (ls-api-call! :editor.getTagObjects tag-name))))

(deftest create-page-with-tag-from-picker
  (testing "type `Badabing #lec`, pick #Lecture in the picker, ↵ creates the tagged page"
    (ensure-tag! "Lecture")
    (open-omnibox!)
    (type-in-omnibox! "Badabing #lec")

    (testing "the picker opens at the token with the existing tag chosen"
      (w/wait-for picker)
      (assert/assert-is-visible (loc/filter picker-chosen :has-text "Lecture"))
      (assert/assert-is-visible (loc/filter typing-pill :has-text "#lec")))

    (testing "↵ writes the tag in its own spelling plus a space, closes the picker and draws a pill"
      (k/enter)
      (w/wait-for-not-visible picker)
      ;; ↵ picked the tag; it did not run a result row
      (assert/assert-is-visible input)
      (assert-input-value "Badabing #Lecture ")
      (assert/assert-is-visible (loc/filter tag-pill :has-text "#Lecture"))
      (assert/assert-have-count new-tag-pill 0))

    (testing "↵ on the create row creates page `Badabing` tagged #Lecture"
      (assert/assert-is-visible (option "New page: Badabing #Lecture" {:selected? true}))
      (assert-row-tags (option "New page: Badabing #Lecture") "#Lecture")
      (picker-gone!)
      (k/enter)
      ;; the Omnibox morphs into the new page
      (w/wait-for (create-dialog-title "Badabing"))
      (assert/assert-is-visible
       (loc/filter (str create-dialog " .block-tags .block-tag a.tag") :has-text "Lecture"))
      (is (contains? (tag-object-titles "Lecture") "Badabing"))
      (k/esc)
      (w/wait-for-not-visible create-dialog))))

(deftest typo-row-swaps-tag-with-tab
  (testing "an unknown #tag one edit away from a tag offers it, and ⇥ swaps it in"
    (ensure-tag! "Lecture")
    (open-omnibox!)
    (type-in-omnibox! "Notes #Lectrue")

    (testing "Esc closes only the picker and keeps the text"
      (w/wait-for picker)
      (k/esc)
      (w/wait-for-not-visible picker)
      (assert/assert-is-visible input)
      (assert-input-value "Notes #Lectrue")
      (assert/assert-is-visible (loc/filter new-tag-pill :has-text "#Lectrue")))

    (testing "a \"Did you mean #Lecture?\" row shows, and ↵ would still create, not swap"
      (assert/assert-is-visible (option #"^Did you mean #Lecture\? · \d+ pages?$"))
      (assert/assert-is-hidden (option #"^Did you mean" {:selected? true})))

    (testing "the page count is metadata: after a dot, not an em dash"
      (let [text (.textContent (.locator (option #"^Did you mean") ".cp__cmdk-item-main-text"))]
        (is (re-matches #"Did you mean #Lecture\? · \d+ pages?" text) text)))

    (testing "⇥ swaps the token for the tag"
      (k/tab)
      (assert-input-value "Notes #Lecture")
      (assert/assert-is-visible (loc/filter tag-pill :has-text "#Lecture"))
      (assert/assert-have-count new-tag-pill 0)
      (assert/assert-is-hidden (option #"^Did you mean"))
      (assert/assert-is-visible (option "New page: Notes #Lecture")))

    (testing "Esc clears the input, a second Esc closes the Omnibox"
      (k/esc)
      (assert-input-value "")
      (k/esc)
      (w/wait-for-not-visible input))))

(deftest closed-picker-uses-existing-tag-whatever-the-case
  (testing "`#reading` with the picker closed is the tag Reading, not a new tag"
    (ensure-tag! "Reading")
    (open-omnibox!)
    (type-in-omnibox! "Margins #reading")
    (w/wait-for picker)
    (k/esc)
    (w/wait-for-not-visible picker)
    (assert-input-value "Margins #reading")

    (testing "the pill and the create row name the existing tag"
      (assert/assert-is-visible (loc/filter tag-pill :has-text "#reading"))
      ;; in its own spelling, after the name as Nodes rows show tags
      (assert/assert-is-visible (option "New page: Margins #Reading" {:selected? true}))
      (assert-row-tags (option "New page: Margins #Reading") "#Reading"))

    (testing "↵ tags the page with Reading"
      (picker-gone!)
      (k/enter)
      (w/wait-for (create-dialog-title "Margins"))
      (is (contains? (tag-object-titles "Reading") "Margins"))
      ;; still one tag of that name, whatever the case
      (is (= 1 (count (ls-api-call! :editor.getTagsByName "reading"))))
      (k/esc)
      (w/wait-for-not-visible create-dialog))))

(deftest clicking-a-row-picks-the-tag
  (testing "clicking #Lecture in the picker picks the tag, as ↵ does"
    (ensure-tag! "Lecture")
    (open-omnibox!)
    (type-in-omnibox! "Clicky #lec")
    (w/wait-for picker)
    (w/click (loc/filter (str picker " [role=option]") :has-text "Lecture"))
    (w/wait-for-not-visible picker)
    (assert-input-value "Clicky #Lecture ")
    (assert/assert-is-visible (loc/filter tag-pill :has-text "#Lecture"))
    ;; the click didn't run the create row with a new tag `lec`
    (is (empty? (ls-api-call! :editor.getTagsByName "lec")))
    (close-omnibox!)
    (w/wait-for-not-visible input)))

(def ^:private typed-pill
  "The pill of the tag being typed, not the copy drawn over it with a
   placeholder or ghost."
  (str typing-pill ":not(.cp__cmdk-tag-slot-pill)"))

(def ^:private results-list ".cmdk-results-list")
(def ^:private footer ".cp__cmdk .hints")
(def ^:private footer-primary ".cp__cmdk .hints .hint-button.is-primary")
(def ^:private picker-keys ".cp__cmdk-tag-picker-footer")

(defn- wait-until
  "Polls `f` until it returns truthy (about 3s), and returns that."
  [f]
  (loop [n 60]
    (or (f)
        (when (pos? n)
          (util/wait-timeout 50)
          (recur (dec n))))))

(defn- list-opacity
  "The computed opacity of the Omnibox's first result group."
  []
  (w/eval-js "getComputedStyle(document.querySelector('.cmdk-results-list').firstElementChild).opacity"))

(defn- caret
  []
  (w/eval-js "document.querySelector('.cp__cmdk-search-input').selectionStart"))

(defn- chosen-title
  "The picker's highlighted row, its name only."
  []
  (w/eval-js (str "document.querySelector('" picker-chosen " .cp__cmdk-tag-picker-row')"
                  ".innerText.split('\\n')[0].trim()")))

(defn- assert-recedes
  "Whether the list and the footer recede behind the picker, its ↵ button
   hidden, or are back."
  [behind?]
  (if behind?
    (do (assert/assert-have-count (str results-list ".is-behind-tag-picker") 1)
        (assert/assert-have-count (str footer ".is-behind-tag-picker") 1)
        (assert/assert-is-hidden footer-primary)
        (is (wait-until #(= "0.45" (list-opacity)))))
    (do (assert/assert-have-count (str results-list ".is-behind-tag-picker") 0)
        (assert/assert-have-count (str footer ".is-behind-tag-picker") 0)
        (assert/assert-is-visible footer-primary)
        (is (wait-until #(= "1" (list-opacity)))))))

(deftest picker-hangs-off-its-pill-and-the-omnibox-recedes
  (ensure-tag! "Lecture")
  (open-omnibox!)
  (type-in-omnibox! "Dimmer #lec")
  (w/wait-for picker)

  (testing "the picker hangs a few px under the pill, its left edge at the pill's"
    (let [pill (.boundingBox (w/-query typed-pill))
          box (.boundingBox (w/-query picker))
          gap (- (.-y box) (+ (.-y pill) (.-height pill)))
          dx (- (.-x box) (.-x pill))]
      (is (<= 4 gap 8) (str "gap " gap))
      (is (<= -8 dx 0) (str "dx " dx))))

  (testing "while it is up the list and the footer recede, and the footer's ↵ button hides"
    (assert-recedes true))

  (testing "Esc closes it and brings them back"
    (k/esc)
    (w/wait-for-not-visible picker)
    (assert-recedes false))

  (testing "⌫ into the token opens it again; deleting the `#` closes it"
    (k/backspace)
    (w/wait-for picker)
    (assert-recedes true)
    (dotimes [_ 3] (k/backspace))
    (assert-input-value "Dimmer ")
    (w/wait-for-not-visible picker)
    (assert/assert-have-count (str results-list ".is-behind-tag-picker") 0)
    (is (wait-until #(= "1" (list-opacity)))))

  (testing "picking a tag brings them back too"
    (type-in-omnibox! "#lec")
    (w/wait-for picker)
    (assert-recedes true)
    (k/enter)
    (w/wait-for-not-visible picker)
    (assert-recedes false))
  (close-omnibox!))

(def ^:private picker-exit "[data-cmdk-tag-picker-exit]")

(defn- record-frames!
  "From the next frame on, note in each (about 90 of them) whether the
   picker is up, whether its fade-in runs, whether the first result
   group's opacity transition runs (and its timing), whether the picker's
   copy fades out where it was (and its timing, whether it's inert and
   hidden from the screen reader), and the input's state: expanded, the
   listbox it controls (whether the Omnibox's own), focused."
  []
  (w/eval-js
   "(() => {
      const log = window.__recedeFrames = [];
      const loop = () => {
        const group = document.querySelector('.cmdk-results-list')?.firstElementChild;
        const picker = document.querySelector('[data-cmdk-tag-picker]');
        const exit = document.querySelector('[data-cmdk-tag-picker-exit]');
        const input = document.querySelector('.cp__cmdk-search-input');
        const timing = el => { const s = getComputedStyle(el); return s.transitionDuration.split(',')[0] + ' ' + s.transitionTimingFunction.split(/,(?![^(]*\\))/)[0]; };
        log.push({picker: !!picker,
                  fade: !!picker && picker.getAnimations().some(a => a.animationName === 'enter'),
                  dim: !!group && group.getAnimations().some(a => a.transitionProperty === 'opacity'),
                  dimTiming: group ? timing(group) : null,
                  exit: !!exit && exit.getAnimations().some(a => a.animationName === 'cmdk-tag-picker-exit'),
                  exitTiming: exit ? getComputedStyle(exit).animationDuration + ' ' + getComputedStyle(exit).animationTimingFunction : null,
                  exitHidden: !!exit && exit.inert && exit.getAttribute('aria-hidden') === 'true',
                  exitIds: exit ? (exit.id ? 1 : 0) + exit.querySelectorAll('[id]').length : 0,
                  dupIds: [...document.querySelectorAll('[id]')].map(e => e.id).filter((id, i, all) => all.indexOf(id) !== i).length,
                  exitRows: exit ? exit.querySelectorAll('[role=option]').length : 0,
                  expanded: input?.getAttribute('aria-expanded') === 'true',
                  controlsList: !!input && input.getAttribute('aria-controls') === document.querySelector('.cmdk-results-list')?.id,
                  focused: !!input && document.activeElement === input});
        if (log.length < 90) requestAnimationFrame(loop);
      };
      requestAnimationFrame(loop);
    })()"))

(defn- recorded-frames
  []
  (json/read-value (w/eval-js "JSON.stringify(window.__recedeFrames)")
                   json/keyword-keys-object-mapper))

(defn- first-frame
  "The first recorded frame where `pred` holds, or nil."
  [pred]
  (first (keep-indexed #(when (pred %2) %1) (recorded-frames))))

(defn- assert-closes-at-once-and-fades
  "Run after the picker was closed while frames were recorded: in the frame
   it's gone the input is the Omnibox list's combobox again, no longer the
   picker's, and keeps the focus, its copy
   (inert, hidden from the screen reader, no id in it, its rows still in
   it) starts fading out, 100ms ease-out, and the list starts
   coming back, the same way; a little later the copy is gone too."
  [rows]
  (let [frames (recorded-frames)
        gone (first (keep-indexed #(when-not (:picker %2) %1) frames))
        f (some->> gone (nth frames))]
    (is (some? gone))
    (is (= gone (first-frame :dim)))
    (is (= gone (first-frame :exit)))
    (is (true? (:controlsList f)) "the input controls the Omnibox's list again")
    (is (true? (:expanded f)) "which shows its rows")
    (is (true? (:focused f)))
    (is (true? (:exitHidden f)))
    (is (zero? (:exitIds f)) "the copy has no id, itself or inside")
    (is (every? #(zero? (:dupIds %)) frames) "no id is on the page twice, in any frame")
    (is (= rows (:exitRows f)))
    (is (= "0.1s cubic-bezier(0, 0, 0.2, 1)" (:exitTiming f)))
    (is (= "0.1s cubic-bezier(0, 0, 0.2, 1)" (:dimTiming f)))
    (is (not (:exit (last frames))))
    (assert/assert-have-count picker-exit 0)))

(deftest the-omnibox-recedes-in-step-with-the-picker
  (ensure-tag! "Lecture")
  (open-omnibox!)
  (type-in-omnibox! "Frames ")
  (util/wait-timeout 500)

  (testing "the list starts receding in the frame the picker starts fading in"
    (record-frames!)
    (type-in-omnibox! "#lec")
    (w/wait-for picker)
    (util/wait-timeout 1000)
    (let [fade (first-frame :fade)]
      (is (some? fade))
      (is (= fade (first-frame :dim)))))

  (testing "Esc: the picker closes at once, its look fades out as the list comes back"
    (let [rows (count (w/query (str picker " [role=option]")))]
      (record-frames!)
      (k/esc)
      (w/wait-for-not-visible picker)
      (util/wait-timeout 1000)
      (assert-closes-at-once-and-fades rows)))

  (testing "a pick: the same, the copy still showing the rows it had"
    (k/backspace)
    (w/wait-for picker)
    (util/wait-timeout 500)
    (let [rows (count (w/query (str picker " [role=option]")))]
      (record-frames!)
      (k/enter)
      (w/wait-for-not-visible picker)
      (util/wait-timeout 1000)
      (assert-input-value "Frames #Lecture ")
      (assert-closes-at-once-and-fades rows)))

  (testing "⌫ back to a lone #: the same, the copy showing the rows `#l` had"
    (type-in-omnibox! "#l")
    (w/wait-for picker)
    (util/wait-timeout 500)
    (let [rows (count (w/query (str picker " [role=option]")))]
      (record-frames!)
      (k/backspace)
      (w/wait-for-not-visible picker)
      (util/wait-timeout 1000)
      (assert-input-value "Frames #Lecture #")
      (assert-closes-at-once-and-fades rows)))
  (close-omnibox!))

(def ^:private inline-style-has-rules-js
  "The selectors of the page's style rules (nested ones too) that hang a
   `:has()` on an inline style (`[style…]`)."
  "(() => {
     const out = [];
     const walk = rules => {
       for (const r of rules) {
         if (r.selectorText && /:has\\([^]*\\[style/.test(r.selectorText)) out.push(r.selectorText);
         if (r.cssRules) walk(r.cssRules);
       }
     };
     for (const s of document.styleSheets) { try { walk(s.cssRules); } catch (e) {} }
     return out;
   })()")

(defn- record-placed-frames!
  "From the next frame on, note in each (about 90 of them) whether the
   picker is placed (Radix has dropped the `animation: none` it holds
   inline until then) and whether the Omnibox is marked as holding it
   placed, which cmdk.css dims the list and the footer by."
  []
  (w/eval-js
   "(() => {
      const log = window.__placedFrames = [];
      const loop = () => {
        const picker = document.querySelector('[data-cmdk-tag-picker]');
        log.push({placed: !!picker && !(picker.getAttribute('style') || '').includes('animation:'),
                  marked: !!document.querySelector('.cp__cmdk[data-cmdk-tag-picker-placed]')});
        if (log.length < 90) requestAnimationFrame(loop);
      };
      requestAnimationFrame(loop);
    })()"))

(defn- assert-marked-while-placed
  "In every recorded frame the Omnibox is marked exactly while the picker
   is placed; the picker is placed in the last one or not (`placed?`)."
  [placed?]
  (is (wait-until #(= 90 (w/eval-js "window.__placedFrames.length"))))
  (let [frames (json/read-value (w/eval-js "JSON.stringify(window.__placedFrames)")
                                json/keyword-keys-object-mapper)]
    (is (every? #(= (:placed %) (:marked %)) frames)
        (str "marked in the frames placed: " (pr-str (map (juxt :placed :marked) frames))))
    (is (= placed? (:placed (last frames))))))

(deftest the-omnibox-is-marked-while-the-picker-is-placed
  (testing "no style rule hangs a :has() on an inline style: then any inline-style write anywhere restyles the whole document"
    (is (= [] (vec (w/eval-js inline-style-has-rules-js)))))
  (ensure-tag! "Lecture")
  (open-omnibox!)
  (type-in-omnibox! "Marks ")
  (util/wait-timeout 500)
  (assert/assert-have-count ".cp__cmdk[data-cmdk-tag-picker-placed]" 0)

  (testing "marked from the frame the picker is placed"
    (record-placed-frames!)
    (type-in-omnibox! "#lec")
    (w/wait-for picker)
    (assert-marked-while-placed true))

  (testing "unmarked in the frame Esc takes it out"
    (record-placed-frames!)
    (k/esc)
    (picker-gone!)
    (assert-marked-while-placed false))

  (testing "back into the token, then a pick: marked and unmarked with it"
    (record-placed-frames!)
    (k/backspace)
    (w/wait-for picker)
    (assert-marked-while-placed true)
    (record-placed-frames!)
    (k/enter)
    (picker-gone!)
    (assert-input-value "Marks #Lecture ")
    (assert-marked-while-placed false))

  (testing "⌫ back to a lone #: unmarked as it goes"
    (type-in-omnibox! "#l")
    (w/wait-for picker)
    (util/wait-timeout 500)
    (record-placed-frames!)
    (k/backspace)
    (picker-gone!)
    (assert-input-value "Marks #Lecture #")
    (assert-marked-while-placed false))
  (close-omnibox!))

(defn- reduce-motion!
  [reduce?]
  (.emulateMedia (w/get-page)
                 (doto (Page$EmulateMediaOptions.)
                   (.setReducedMotion (if reduce? ReducedMotion/REDUCE ReducedMotion/NO_PREFERENCE)))))

(deftest with-reduced-motion-the-omnibox-recedes-and-returns-at-once
  (ensure-tag! "Lecture")
  (reduce-motion! true)
  (try
    (open-omnibox!)
    (type-in-omnibox! "Frames ")
    (util/wait-timeout 500)
    (testing "no transition: the list is back in the frame the picker is gone, and nothing fades out"
      (type-in-omnibox! "#lec")
      (w/wait-for picker)
      ;; placed (Radix holds an inline `animation: none` until then): it has
      ;; no fade-in, the shared one's zoom and slide, either
      (is (wait-until #(false? (w/eval-js "(document.querySelector('[data-cmdk-tag-picker]').getAttribute('style') || '').includes('animation:')"))))
      (is (= "none" (w/eval-js "getComputedStyle(document.querySelector('[data-cmdk-tag-picker]')).animationName")))
      (is (zero? (w/eval-js "document.querySelector('[data-cmdk-tag-picker]').getAnimations().length")))
      (is (wait-until #(= "0.45" (list-opacity))))
      (record-frames!)
      (k/esc)
      (w/wait-for-not-visible picker)
      (util/wait-timeout 1000)
      (let [frames (recorded-frames)
            gone (first (keep-indexed #(when-not (:picker %2) %1) frames))]
        (is (some? gone))
        (is (nil? (first-frame :dim)))
        (is (nil? (first-frame :exit)))
        (is (= "1" (list-opacity)))
        (assert/assert-have-count picker-exit 0)))
    (close-omnibox!)
    (finally
      (reduce-motion! false))))

(defn- keycap
  "A keycap in the picker's footer."
  [text]
  (loc/filter (str picker-keys " kbd") :has-text text))

(def ^:private status ".cp__cmdk-input-wrap [role=status]")

(deftest picker-footer-keys-do-what-they-say
  (ensure-tag! "Lecture")
  (ensure-tag! "Lectern")
  (open-omnibox!)

  (testing "on a tag the footer says ↑↓ choose · ↵ Tab add · Esc keep as text"
    (type-in-omnibox! "Keys #lec")
    (w/wait-for picker)
    (assert/assert-is-visible (loc/filter picker-keys :has-text "choose"))
    (assert/assert-is-visible (loc/filter picker-keys :has-text "add"))
    (assert/assert-is-visible (keycap "Tab"))
    (assert/assert-is-visible (loc/filter picker-keys :has-text "keep as text"))
    (assert/assert-is-hidden (loc/filter picker-keys :has-text "create")))

  (testing "↑↓ choose: they move the highlight"
    (let [first-title (chosen-title)]
      (k/arrow-down)
      (is (wait-until #(not= first-title (chosen-title))))
      (k/arrow-up)
      (is (wait-until #(= first-title (chosen-title))))))

  (testing "↵ add: ↵ adds the chosen tag as a pill, caret after it"
    (let [title (chosen-title)
          value (str "Keys #" title " ")]
      (k/enter)
      (w/wait-for-not-visible picker)
      (assert-input-value value)
      (is (= (count value) (caret)))
      (assert/assert-is-visible (loc/filter tag-pill :has-text (str "#" title)))
      (.hasText (assert/assert-that (w/-query status)) (str title " tag added"))))

  (testing "Tab add: Tab adds the chosen tag as a pill, caret after it"
    (w/fill input "")
    (type-in-omnibox! "Keys #lectu")
    (w/wait-for picker)
    (k/tab)
    (w/wait-for-not-visible picker)
    (assert-input-value "Keys #Lecture ")
    (is (= 14 (caret)))
    (assert/assert-is-visible (loc/filter tag-pill :has-text "#Lecture"))
    (.hasText (assert/assert-that (w/-query status)) "Lecture tag added")
    (assert/assert-is-visible input))

  (testing "with the caret back in the text there's no preview, and the footer drops Tab"
    (w/fill input "")
    (type-in-omnibox! "Keys #lectu")
    (w/wait-for picker)
    (assert/assert-is-visible (keycap "Tab"))
    (k/arrow-left)
    (assert/assert-is-hidden (keycap "Tab"))
    (assert/assert-is-visible (loc/filter picker-keys :has-text "add")))

  (testing "Esc keep as text: Esc closes the picker and leaves the text as it is"
    (w/fill input "")
    (type-in-omnibox! "Keys #lect")
    (w/wait-for picker)
    (k/esc)
    (w/wait-for-not-visible picker)
    (assert-input-value "Keys #lect")
    (assert/assert-is-visible input))

  (testing "on New tag the footer says ↵ create, and ↵ creates it with the page"
    (w/fill input "")
    (type-in-omnibox! "Footer keys #Qwzx")
    (w/wait-for picker)
    (assert/assert-is-visible (loc/filter picker-chosen :has-text "New tag"))
    (assert/assert-is-visible (loc/filter picker-keys :has-text "create"))
    (assert/assert-is-hidden (loc/filter picker-keys :has-text "add"))
    (assert/assert-is-hidden (keycap "Tab"))
    (k/enter)
    (w/wait-for-not-visible picker)
    (assert-input-value "Footer keys #Qwzx ")
    (assert/assert-is-visible (loc/filter new-tag-pill :has-text "#Qwzx"))
    (.hasText (assert/assert-that (w/-query status)) "New tag Qwzx added")
    (picker-gone!)
    (k/enter)
    (w/wait-for (create-dialog-title "Footer keys"))
    (is (contains? (tag-object-titles "Qwzx") "Footer keys"))
    (k/esc)
    (w/wait-for-not-visible create-dialog)))

(deftest tab-and-arrow-right-take-the-preview-alike
  (ensure-tag! "Lecture")
  (open-omnibox!)
  (doseq [[key-name press!] [["→" k/arrow-right] ["Tab" k/tab]]]
    (testing (str key-name " at the end of the text on a tag adds it as a pill")
      (w/fill input "")
      (type-in-omnibox! "Same #lectu")
      (w/wait-for picker)
      (press!)
      (w/wait-for-not-visible picker)
      (assert-input-value "Same #Lecture ")
      (is (= 14 (caret)))
      (assert/assert-is-visible (loc/filter tag-pill :has-text "#Lecture"))))

  ;; With no preview Tab is the browser's too: see
  ;; `tab-without-a-preview-is-the-browsers`.
  (testing "→ on New tag creates nothing: the text field's own →, the caret already at the end"
    (w/fill input "")
    (type-in-omnibox! "Same #Zyxq")
    (w/wait-for picker)
    (assert/assert-is-visible (loc/filter picker-chosen :has-text "New tag"))
    (k/arrow-right)
    (assert-input-value "Same #Zyxq")
    (is (= 10 (caret)))
    (assert/assert-is-visible picker)
    (is (empty? (ls-api-call! :editor.getTagsByName "Zyxq"))))

  (testing "→ with the caret mid-text moves the caret, as the text field's →, and adds nothing"
    (w/fill input "")
    (type-in-omnibox! "Same #lect")
    (w/wait-for picker)
    (k/arrow-left)
    (is (wait-until #(= 9 (caret))))
    (k/arrow-right)
    (is (wait-until #(= 10 (caret))))
    (assert-input-value "Same #lect")
    (assert/assert-is-visible picker)
    (assert/assert-is-visible input))
  (close-omnibox!))

(deftest existing-title-opens-or-adds-the-tag
  (testing "a title that names a page already offers to open it or add the tag, never a second page"
    (ensure-tag! "Lecture")
    (when-not (ls-api-call! :editor.getPage "Seminar notes")
      (ls-api-call! :editor.createPage "Seminar notes"))
    (let [page-uuid (get (ls-api-call! :editor.getPage "Seminar notes") "uuid")]
      (open-omnibox!)
      (type-in-omnibox! "Seminar notes #Lecture")
      (w/wait-for picker)
      (k/esc)
      (w/wait-for-not-visible picker)

      (testing "Open is the default row, Add the second"
        (assert/assert-is-visible (option "Open page: Seminar notes" {:selected? true}))
        (assert/assert-is-visible (option "Add #Lecture to this page")))

      (testing "↓ ↵ adds the tag to that page"
        (picker-gone!)
        (k/arrow-down)
        (assert/assert-is-visible (option "Add #Lecture to this page" {:selected? true}))
        (k/enter)
        (w/wait-for (create-dialog-title "Seminar notes"))
        ;; the page that was there got the tag
        (is (some #(= page-uuid (get % "uuid")) (ls-api-call! :editor.getTagObjects "Lecture")))
        (k/esc)
        (w/wait-for-not-visible create-dialog)))))

(deftest enter-right-after-retyping-creates-the-new-title
  (testing "↵ hard on replacing the text creates what is typed, not the title before"
    (open-omnibox!)
    (w/fill input "Alpha Zed")
    (assert/assert-is-visible (option "New page: Alpha Zed" {:selected? true}))
    ;; replace the text and press ↵ in the same task, before the rows render
    ;; again: the highlighted row still says Alpha Zed
    (w/eval-js
     "(() => {
        const el = document.querySelector('.cp__cmdk-search-input');
        el.focus();
        el.select();
        document.execCommand('insertText', false, 'Beta Qux');
        el.dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true}));
      })()")
    (w/wait-for (create-dialog-title "Beta Qux"))
    (is (some? (ls-api-call! :editor.getPage "Beta Qux")))
    (is (nil? (ls-api-call! :editor.getPage "Alpha Zed")))
    (k/esc)
    (w/wait-for-not-visible create-dialog)))

(defn- ensure-page!
  [title]
  (when-not (ls-api-call! :editor.getPage title)
    (ls-api-call! :editor.createPage title)))

(defn- main-page-title
  [title]
  (.getByText (w/-query "#main-content-container div[data-testid='page title']")
              title
              (.setExact (Locator$GetByTextOptions.) true)))

(deftest enter-right-after-retyping-opens-the-page-typed
  (testing "↵ hard on retyping a page's title opens that page, not the top hit for the text before"
    (ensure-page! "Kestrel")
    (ensure-page! "Osprey")
    (open-omnibox!)
    (w/fill input "Kestrel")
    (assert/assert-is-visible (option "Kestrel" {:selected? true}))
    ;; in one task, before the 150 ms search: the highlighted row is still Kestrel
    (w/eval-js
     "(() => {
        const el = document.querySelector('.cp__cmdk-search-input');
        el.focus();
        el.select();
        document.execCommand('insertText', false, 'Osprey');
        el.dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true}));
      })()")
    (w/wait-for (main-page-title "Osprey"))
    (w/wait-for-not-visible input)
    (is (= "Osprey" (page/get-page-name)))))

(deftest enter-right-after-retyping-an-alias-takes-its-page
  (testing "Shift+↵ hard on retyping an alias's title opens the page it's an alias of, as its search row does"
    (ensure-page! "Kestrel")
    (ensure-page! "Lecture hall")
    (ensure-page! "Lect")
    (ls-api-call! :editor.upsertBlockProperty
                  (get (ls-api-call! :editor.getPage "Lecture hall") "uuid")
                  "block/alias"
                  (get (ls-api-call! :editor.getPage "Lect") "id"))
    (ls-api-call! :app.clearRightSidebarBlocks)
    (open-omnibox!)
    (w/fill input "Kestrel")
    (assert/assert-is-visible (option "Kestrel" {:selected? true}))
    (try
      (w/eval-js
       "(() => {
          const el = document.querySelector('.cp__cmdk-search-input');
          el.focus();
          el.select();
          document.execCommand('insertText', false, 'Lect');
          el.dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, shiftKey: true, bubbles: true, cancelable: true}));
        })()")
      (w/wait-for (loc/filter "#right-sidebar .sidebar-item" :has-text "Lecture hall"))
      (is (= 1 (.count (w/-query "#right-sidebar .sidebar-item"))) "not the alias page beside it")
      (finally
        (ls-api-call! :app.clearRightSidebarBlocks)
        (ls-api-call! :app.setRightSidebarVisible false)
        (close-omnibox!)))))

(defn- alias!
  "Makes page `alias-title` an alias of page `title`."
  [title alias-title]
  (ensure-page! title)
  (ensure-page! alias-title)
  (ls-api-call! :editor.upsertBlockProperty
                (get (ls-api-call! :editor.getPage title) "uuid")
                "block/alias"
                (get (ls-api-call! :editor.getPage alias-title) "id")))

(defn- type-and-enter-at-once!
  "Types `text` in the Omnibox and presses ↵ (⇧↵ with `shift?`) in one task,
  before the 150 ms search; for each further `shift?`, again in that task,
  so before the first ↵'s page is looked up."
  [text & shifts]
  (w/eval-js
   (format "(() => {
              const el = document.querySelector('.cp__cmdk-search-input');
              el.focus();
              el.select();
              document.execCommand('insertText', false, %s);
              for (const shiftKey of %s) {
                el.dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, shiftKey, bubbles: true, cancelable: true}));
              }
            })()"
           (pr-str text) (json/write-value-as-string (map boolean shifts)))))

(defn- on-main-thread?
  "Whether the app's main thread holds page `title`, read without loading it."
  [title]
  (w/eval-js (format "logseq.sdk.debug.page_on_main_thread(%s)" (pr-str title))))

(deftest enter-right-after-typing-an-alias-takes-its-page-not-loaded-yet
  (testing "↵ and ⇧↵ hard on typing an alias's title take the page it's an alias of, that page not on the main thread"
    (alias! "Seminar room" "Semr")
    (alias! "Studio hall" "Stdh")
    ;; after a reload the main thread holds the 15 pages updated last (and
    ;; every tag and property): newer pages push these out
    (doseq [i (range 20)]
      (ls-api-call! :editor.createPage (str "Later page " i)))
    (settings/refresh-test-env!)
    (ls-api-call! :app.clearRightSidebarBlocks)
    (try
      (open-omnibox!)
      (is (false? (on-main-thread? "Seminar room")) "the page Semr is an alias of, not loaded before ↵")
      (type-and-enter-at-once! "Semr" false)
      (w/wait-for (main-page-title "Seminar room"))
      (w/wait-for-not-visible input)
      (is (= "Seminar room" (page/get-page-name)) "not the empty alias page")
      (is (true? (on-main-thread? "Seminar room")) "loaded once open: the check above can tell")
      (open-omnibox!)
      (is (false? (on-main-thread? "Studio hall")) "the page Stdh is an alias of, not loaded before ⇧↵")
      (type-and-enter-at-once! "Stdh" true)
      (w/wait-for (loc/filter "#right-sidebar .sidebar-item" :has-text "Studio hall"))
      (is (= 1 (.count (w/-query "#right-sidebar .sidebar-item"))) "not the alias page beside it")
      (finally
        (ls-api-call! :app.clearRightSidebarBlocks)
        (ls-api-call! :app.setRightSidebarVisible false)
        (close-omnibox!)))))

(def ^:private main-title
  "The main page's title alone: the title area of a page shows its aliases too."
  "#main-content-container div[data-testid='page title'] .block-title-wrap")

(defn- back-leaves!
  "Goes Back once, which is to leave the page just opened for page `title`:
  opened twice, it would still show. (`history.length` stops at 50.)"
  [title]
  (w/eval-js "history.back()")
  (w/wait-for (.getByText (w/-query main-title) title (.setExact (Locator$GetByTextOptions.) true)))
  (is (= title (util/get-text main-title)) "one Back leaves it"))

(deftest enter-again-before-the-page-is-looked-up-opens-it-once
  (testing "↵ pressed again, or ⇧↵, while the first ↵'s page is looked up opens it once"
    (alias! "Music room" "Musr")
    (ls-api-call! :app.clearRightSidebarBlocks)
    (try
      (let [before (page/get-page-name)]
        (open-omnibox!)
        (type-and-enter-at-once! "Musr" false false true)
        (w/wait-for (main-page-title "Music room"))
        (w/wait-for-not-visible input)
        ;; a second opening would follow the first at once
        (util/wait-timeout 500)
        (is (= "Music room" (page/get-page-name)))
        (is (zero? (.count (w/-query "#right-sidebar .sidebar-item"))) "⇧↵ opened nothing beside it")
        (back-leaves! before))
      (finally
        (ls-api-call! :app.clearRightSidebarBlocks)
        (ls-api-call! :app.setRightSidebarVisible false)
        (close-omnibox!)))))

(deftest enter-on-a-row-chosen-while-the-typed-page-is-looked-up-opens-that-row-once
  (testing "↵, a row chosen before that ↵'s page is looked up, then ↵: the row's page opens, once, and not the page looked up after"
    ;; staying on the page the test opened on
    (doseq [title ["Lantern hall" "Lantern shop"]]
      (ls-api-call! :editor.createPage title nil {:redirect false}))
    (try
      (let [before (page/get-page-name)]
        (open-omnibox!)
        (w/fill input "Lantern")
        ;; its rows in: Lantern shop's (as a page, and recently updated)
        (w/wait-for (.first (option "Lantern shop")))
        ;; in one task, so before the first ↵'s page is looked up
        (w/eval-js "(() => {
                      const el = document.querySelector('.cp__cmdk-search-input');
                      const enter = () => el.dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true}));
                      el.focus();
                      el.setSelectionRange(el.value.length, el.value.length);
                      document.execCommand('insertText', false, ' hall');
                      enter();
                      const row = [...document.querySelectorAll('[data-cmdk-item]')].find(r => r.textContent.includes('Lantern shop'));
                      row.dispatchEvent(new MouseEvent('mousemove', {bubbles: true, movementX: 1}));
                      enter();
                    })()")
        (w/wait-for (main-page-title "Lantern shop"))
        (w/wait-for-not-visible input)
        ;; the page the first ↵ looked up would open right after
        (util/wait-timeout 500)
        (is (= "Lantern shop" (page/get-page-name)) "not Lantern hall, the text the first ↵ looked up")
        (back-leaves! before))
      (finally
        (close-omnibox!)))))

(deftest enter-then-the-omnibox-dismissed-before-its-page-is-looked-up-opens-nothing
  (testing "↵, then the Omnibox dismissed before that ↵'s page is looked up: no page opens after"
    ;; staying on the page the test opened on
    (ls-api-call! :editor.createPage "Quartz hall" nil {:redirect false})
    (doseq [[how dismiss!] [["Esc, Esc: the text cleared, then the Omnibox closed" "key('Escape', 27); key('Escape', 27);"]
                            ["a click outside" "document.querySelector('.ui__dialog-overlay').dispatchEvent(new PointerEvent('pointerdown', {bubbles: true, cancelable: true, pointerType: 'mouse', button: 0, isPrimary: true}));"]]]
      (testing how
        (let [before (util/get-text main-title)]
          (open-omnibox!)
          ;; in one task, so before the ↵'s page is looked up
          (w/eval-js (format "(() => {
                                const el = document.querySelector('.cp__cmdk-search-input');
                                const key = (key, keyCode) => el.dispatchEvent(new KeyboardEvent('keydown', {key, code: key, keyCode, which: keyCode, bubbles: true, cancelable: true}));
                                el.focus();
                                el.select();
                                document.execCommand('insertText', false, 'Quartz hall');
                                key('Enter', 13);
                                %s
                              })()"
                             dismiss!))
          (w/wait-for-not-visible input)
          ;; the page the ↵ looked up would open right after
          (util/wait-timeout 500)
          (is (= before (util/get-text main-title)) "still on the page it was on"))))))

(deftest a-page-becomes-a-tag-only-through-its-convert-row
  (testing "pasting `New meeting #Research` + ↵, Research a page, leaves Research a page"
    (when-not (ls-api-call! :editor.getPage "Research")
      (ls-api-call! :editor.createPage "Research"))
    (open-omnibox!)
    ;; pasted, and ↵ straight after
    (w/fill input "New meeting #Research")
    (k/enter)

    (testing "the row says why it can't be done, and nothing changed"
      (assert/assert-is-visible
       (option "New page: New meeting #Research — \"Research\" is a page, not a tag" {:selected? true}))
      (assert/assert-is-visible (option "Convert to tag: Research"))
      (is (nil? (ls-api-call! :editor.getTag "Research")) "Research is still a page")
      (is (empty? (ls-api-call! :editor.getTagsByName "Research")) "and no tag of that name was made")
      (is (nil? (ls-api-call! :editor.getPage "New meeting"))))

    (testing "↓ ↵ on Convert to tag: Research converts it, and the create row takes the tag"
      (k/arrow-down)
      (assert/assert-is-visible (option "Convert to tag: Research" {:selected? true}))
      (k/enter)
      (assert/assert-is-visible (option "New page: New meeting #Research" {:selected? true}))
      (is (some? (ls-api-call! :editor.getTag "Research")))
      (is (= 1 (count (ls-api-call! :editor.getTagsByName "Research")))))

    (testing "↵ then creates New meeting tagged #Research"
      (k/enter)
      (w/wait-for (create-dialog-title "New meeting"))
      (is (contains? (tag-object-titles "Research") "New meeting"))
      (k/esc)
      (w/wait-for-not-visible create-dialog))))

(def ^:private tag-hint ".cp__cmdk-tag-layer.is-active .cp__cmdk-tag-hint")

(def ^:private frame-sampler
  "Checks every frame until stopped: that the tag picker's \"tag\"
  placeholder (in the pill of a `#` with no name yet, or a popover holding
  it) covers no result row or group header, and that a create tile draws no `tie-*` icon
  before its font has loaded (an empty tile)."
  "(() => {
     const s = window.__cmdkFrames = {frames: 0, bad: [], stop: false};
     const box = el => el.getBoundingClientRect();
     const meets = (a, b) => a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom;
     const tieFont = () => [...document.fonts].find(f => f.family.replace(/[\"']/g, '') === 'tabler-icons-extension');
     const tick = () => {
       if (s.stop) return;
       s.frames++;
       const value = document.querySelector('.cp__cmdk-search-input')?.value;
       const rows = [...document.querySelectorAll('.cmdk-results-list [data-cmdk-item], .cmdk-results-list .h-8')].map(box);
       for (const hint of document.querySelectorAll('.cp__cmdk-tag-layer.is-active .cp__cmdk-tag-hint, [data-cmdk-tag-picker]:has(.cp__cmdk-tag-picker-empty)')) {
         if (rows.some(r => meets(box(hint), r))) s.bad.push({value, what: 'hint over a row'});
       }
       if (document.querySelector('.cmdk-results-list .list-item-icon--create .tie') && tieFont()?.status !== 'loaded') {
         s.bad.push({value, what: 'create tile icon before its font'});
       }
       requestAnimationFrame(tick);
     };
     requestAnimationFrame(tick);
   })()")

(defn- stop-sampling!
  "Stop `frame-sampler`: {\"frames\" n \"bad\" [...]}."
  []
  (json/read-value
   (w/eval-js "(() => { const s = window.__cmdkFrames; s.stop = true; return JSON.stringify(s); })()")))

(defn- group-titles
  []
  (json/read-value
   (w/eval-js "JSON.stringify([...document.querySelectorAll('.cmdk-results-list .h-8 .font-bold')].map(el => el.textContent))")))

(defn- settled-group-titles
  "The result groups once the search for the input has landed (no change
  for 500 ms)."
  []
  (loop [groups (group-titles) tries 10]
    (util/wait-timeout 500)
    (let [groups' (group-titles)]
      (if (or (= groups groups') (zero? tries))
        groups'
        (recur groups' (dec tries))))))

(deftest tag-hint-covers-no-row
  (testing "a `#` with no name yet shows its placeholder in its pill, never over a result row"
    (open-omnibox!)
    (try
      (w/eval-js frame-sampler)
      (testing "# on the empty input: the results stay those of the empty input"
        (let [groups (settled-group-titles)]
          (is (seq groups))
          (type-in-omnibox! "#")
          (assert/assert-is-visible (loc/filter tag-hint :has-text "tag"))
          (is (not (w/visible? picker)) "no popover with nothing to list")
          (is (= groups (settled-group-titles)))

          (testing "and ⌫ leaves them as they were"
            (k/backspace)
            (assert/assert-have-count tag-hint 0)
            (is (= groups (settled-group-titles))))))

      (testing "Rerun plan #: the create row stays clear of the hint"
        (type-in-omnibox! "Rerun plan #")
        (assert/assert-is-visible (loc/filter tag-hint :has-text "tag"))
        (assert/assert-is-visible (option "New page: Rerun plan"))
        (is (not (w/visible? picker))))

      (testing "a letter opens the picker with its rows, and the create row takes the tag"
        (util/press-seq "w" {:delay 20})
        (w/wait-for picker)
        (assert/assert-have-count tag-hint 0)
        (assert-row-tags (option "New page: Rerun plan #w") "#w"))

      (testing "⌫ back to the lone #: the picker goes and the hint comes back"
        (k/backspace)
        (w/wait-for-not-visible picker)
        (assert/assert-is-visible (loc/filter tag-hint :has-text "tag")))

      (testing "⌫ the #: the hint goes with it"
        (k/backspace)
        (assert/assert-have-count tag-hint 0)
        (assert-input-value "Rerun plan "))

      (let [{:strs [frames bad]} (stop-sampling!)]
        (is (pos? frames))
        (is (empty? bad) "no frame drew the hint over a row, or an empty create tile"))
      (finally
        (close-omnibox!)))))

(defn- drawn-where-the-input-has-it?
  "Whether the colour layer draws the input's text, and `word` (its last
  occurrence) as far in as the input's own font puts it, so each glyph sits
  where the input's caret, selection and clicks put it. The pill drawn over
  the one being typed (its placeholder or ghost in the name slot) is no text
  of the input."
  [word]
  (w/eval-js (str "((word) => {
     const el = document.querySelector('.cp__cmdk-search-input');
     const layer = document.querySelector('.cp__cmdk-tag-layer.is-active .cp__cmdk-tag-layer-text');
     if (!layer) return false;
     const flow = layer.cloneNode(true);
     flow.querySelectorAll('.cp__cmdk-tag-slot-pill').forEach(n => n.remove());
     if (flow.textContent !== el.value) return false;
     const at = el.value.lastIndexOf(word);
     const style = getComputedStyle(el);
     const ctx = document.createElement('canvas').getContext('2d');
     ctx.font = style.font;
     ctx.letterSpacing = style.letterSpacing;
     const expected = ctx.measureText(el.value.slice(0, at)).width;
     const texts = [];
     const walker = document.createTreeWalker(layer, NodeFilter.SHOW_TEXT);
     for (let n = walker.nextNode(); n; n = walker.nextNode()) {
       if (!n.parentElement.closest('.cp__cmdk-tag-slot-pill')) texts.push(n);
     }
     const left = (node, i) => { const r = document.createRange(); r.setStart(node, i); r.setEnd(node, i + 1); return r.getBoundingClientRect().left; };
     let seen = 0;
     for (const n of texts) {
       if (at < seen + n.data.length) return Math.abs(left(n, at - seen) - left(texts[0], 0) - expected) < 1;
       seen += n.data.length;
     }
     return false;
   })(" (json/write-value-as-string word) ")")))

(defn- slot-on-the-input-line?
  "Whether the pill drawn over the one being typed (its placeholder or ghost
  in the name slot) sits on the input's line, as the vertical half of
  `drawn-where-the-input-has-it?`: its first glyph's top within 0.5px of the
  same glyph in the layer's own text (where the input has it), and its box
  within 0.5px of the pill's, so nothing jumps up or down as the slot comes
  and goes."
  []
  (w/eval-js "(() => {
     const pill = document.querySelector('.cp__cmdk-tag-layer.is-active .cp__cmdk-tag.has-slot');
     const over = pill && pill.querySelector('.cp__cmdk-tag-slot-pill');
     const typed = pill && pill.querySelector('.cp__cmdk-tag-typed');
     if (!over || !typed) return false;
     const glyphTop = root => {
       const w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
       for (let n = w.nextNode(); n; n = w.nextNode()) {
         if (n.data.length) { const r = document.createRange(); r.setStart(n, 0); r.setEnd(n, 1); return r.getBoundingClientRect().top; }
       }
     };
     const a = pill.getBoundingClientRect(), b = over.getBoundingClientRect();
     return Math.abs(glyphTop(over) - glyphTop(typed)) <= 0.5
       && Math.abs(a.top - b.top) <= 0.5 && Math.abs(a.bottom - b.bottom) <= 0.5;
   })()"))

(defn- caret-at
  []
  (w/eval-js "document.querySelector('.cp__cmdk-search-input').selectionStart"))

(deftest tag-hint-moves-no-text
  (testing "an empty tag with text after it (`#[[]] hello`) shows no placeholder, and the text stays put"
    (open-omnibox!)
    (try
      (type-in-omnibox! "#[[a]] hello")
      (assert-input-value "#[[a]] hello")
      (is (drawn-where-the-input-has-it? "hello"))
      ;; the caret after the a, then ⌫: the picker opens on the empty tag
      (w/eval-js "(() => { const el = document.querySelector('.cp__cmdk-search-input'); el.focus(); el.setSelectionRange(4, 4); })()")
      (k/backspace)
      (assert-input-value "#[[]] hello")
      (assert/assert-is-visible typing-pill)
      (assert/assert-have-count tag-hint 0)
      (is (drawn-where-the-input-has-it? "hello") "hello stays where the input has it")
      (assert/assert-is-visible (option "New tag: hello"))

      (testing "at the end the placeholder shows in the new pill, over no text"
        (w/eval-js "(() => { const el = document.querySelector('.cp__cmdk-search-input'); el.focus(); el.setSelectionRange(el.value.length, el.value.length); })()")
        (type-in-omnibox! " #")
        (assert/assert-is-visible (loc/filter tag-hint :has-text "tag"))
        (is (w/eval-js "(() => {
               const el = document.querySelector('.cp__cmdk-search-input');
               return document.querySelector('.cp__cmdk-tag-layer.is-active .cp__cmdk-tag.has-slot')?.dataset.tokenStart == el.value.length - 1;
             })()"))
        (is (drawn-where-the-input-has-it? "hello"))
        (is (slot-on-the-input-line?)))
      (finally
        (close-omnibox!)))))

(deftest tag-placeholder-holds-the-empty-name
  (testing "the placeholder shows only while the tag has no name, inside its pill"
    (open-omnibox!)
    (try
      (type-in-omnibox! "#")
      (assert/assert-is-visible (loc/filter tag-hint :has-text "tag"))
      (is (drawn-where-the-input-has-it? "#"))
      (is (slot-on-the-input-line?))

      (testing "the first character, [ too, takes it away"
        (type-in-omnibox! "[")
        (assert-input-value "#[")
        (assert/assert-have-count tag-hint 0))

      (testing "#[[ closes its brackets around the caret, the placeholder between them"
        (type-in-omnibox! "[")
        (assert-input-value "#[[]]")
        (is (= 3 (caret-at)))
        (assert/assert-is-visible (loc/filter tag-hint :has-text "tag"))
        (is (drawn-where-the-input-has-it? "]]"))
        (is (slot-on-the-input-line?)))

      (testing "text typed there goes inside the brackets, and names the tag to create"
        (type-in-omnibox! "hello")
        (assert-input-value "#[[hello]]")
        (assert/assert-have-count tag-hint 0)
        (is (drawn-where-the-input-has-it? "]]"))
        ;; the picker's New tag, not the list's Create tag, while it's up
        (assert/assert-is-visible (loc/filter picker-chosen :has-text "hello"))
        (assert/assert-have-count (option #"^New tag: hello") 0)
        (assert/assert-have-count (option #"\[\[\]\]") 0))

      (testing "typing the closing ]] steps over them"
        (type-in-omnibox! "]]")
        (assert-input-value "#[[hello]]")
        (is (= 10 (caret-at))))
      (finally
        (close-omnibox!)))))

(def ^:private ghost ".cp__cmdk-tag-layer.is-active .cp__cmdk-tag-ghost")

(defn- inside-its-pill?
  "Whether the element `selector` is drawn inside the pill it is in."
  [selector]
  (w/eval-js (str "((sel) => {
     const el = document.querySelector(sel);
     const pill = el && el.closest('.cp__cmdk-tag');
     if (!pill) return false;
     const a = el.getBoundingClientRect(), b = pill.getBoundingClientRect();
     return a.width > 0 && a.left >= b.left && a.right <= b.right && a.top >= b.top && a.bottom <= b.bottom;
   })(" (json/write-value-as-string selector) ")")))

(defn- ghost-at-the-caret?
  "Whether the ghost starts where the input's caret is."
  []
  (w/eval-js "(() => {
     const el = document.querySelector('.cp__cmdk-search-input');
     const layer = document.querySelector('.cp__cmdk-tag-layer.is-active .cp__cmdk-tag-layer-text');
     const g = layer && layer.querySelector('.cp__cmdk-tag-ghost');
     if (!g) return false;
     const style = getComputedStyle(el);
     const ctx = document.createElement('canvas').getContext('2d');
     ctx.font = style.font;
     ctx.letterSpacing = style.letterSpacing;
     const first = document.createTreeWalker(layer, NodeFilter.SHOW_TEXT).nextNode();
     const r = document.createRange();
     r.setStart(first, 0);
     r.setEnd(first, 1);
     const x = r.getBoundingClientRect().left + ctx.measureText(el.value.slice(0, el.selectionStart)).width;
     return Math.abs(g.getBoundingClientRect().left - x) < 1;
   })()"))

(defn- slot-pill-text
  []
  (w/eval-js "document.querySelector('.cp__cmdk-tag-layer.is-active .cp__cmdk-tag-slot-pill')?.textContent"))

(deftest ghost-goes-on-inside-the-pill
  (testing "a completion's ghost continues the typed name in its pill, right at the caret"
    (ensure-tag! "Experiment")
    (ensure-tag! "Fall 2026")
    (open-omnibox!)
    (try
      (type-in-omnibox! "#E")
      (assert/assert-is-visible (loc/filter ghost :has-text "xperiment"))
      (is (inside-its-pill? ghost))
      (is (ghost-at-the-caret?))
      (is (= "#Experiment" (slot-pill-text)))
      (is (drawn-where-the-input-has-it? "E"))
      (is (slot-on-the-input-line?))

      (testing "⌫ to an empty name: the placeholder takes the same slot"
        (k/backspace)
        (assert/assert-have-count ghost 0)
        (assert/assert-is-visible (loc/filter tag-hint :has-text "tag"))
        (is (inside-its-pill? tag-hint))
        (is (= "#tag" (slot-pill-text)))
        (is (slot-on-the-input-line?)))

      (testing "#[[fall|]]: the ghost goes before the closing brackets"
        (k/backspace)
        (type-in-omnibox! "#[[fall")
        (assert-input-value "#[[fall]]")
        (assert/assert-is-visible (loc/filter ghost :has-text "2026"))
        (is (inside-its-pill? ghost))
        (is (ghost-at-the-caret?))
        (is (= "#[[fall 2026]]" (slot-pill-text)))
        (is (drawn-where-the-input-has-it? "]]") "the input's ]] stays where it has it")
        (is (slot-on-the-input-line?)))
      (finally
        (close-omnibox!)))))

(def ^:private slot-sampler
  "Records every frame until stopped: the input's value, whether the
  placeholder shows, and the text the colour layer draws (the pill drawn
  over the one being typed aside), or null while it draws none."
  "(() => {
     const s = window.__slotFrames = {frames: [], stop: false};
     const tick = () => {
       if (s.stop) return;
       const el = document.querySelector('.cp__cmdk-search-input');
       const layer = document.querySelector('.cp__cmdk-tag-layer.is-active .cp__cmdk-tag-layer-text');
       let flow = null;
       if (layer) {
         const c = layer.cloneNode(true);
         c.querySelectorAll('.cp__cmdk-tag-slot-pill').forEach(n => n.remove());
         flow = c.textContent;
       }
       s.frames.push({value: el.value, hint: !!document.querySelector('.cp__cmdk-tag-layer.is-active .cp__cmdk-tag-hint'), flow});
       requestAnimationFrame(tick);
     };
     requestAnimationFrame(tick);
   })()")

(deftest tag-placeholder-goes-on-the-first-character
  (testing "no frame draws the placeholder with a character in its slot, nor fades it out"
    (open-omnibox!)
    (try
      (w/eval-js slot-sampler)
      (type-in-omnibox! "#")
      (assert/assert-is-visible (loc/filter tag-hint :has-text "tag"))
      (type-in-omnibox! "E")
      (assert-input-value "#E")
      (k/backspace)
      (assert/assert-is-visible (loc/filter tag-hint :has-text "tag"))
      (type-in-omnibox! "[[f")
      (assert-input-value "#[[f]]")
      (util/wait-timeout 200)
      (let [frames (json/read-value
                    (w/eval-js "(() => { const s = window.__slotFrames; s.stop = true; return JSON.stringify(s.frames); })()"))]
        (is (some #(get % "hint") frames) "the placeholder showed")
        (is (empty? (filter #(and (get % "hint") (not (#{"#" "#[[]]"} (get % "value")))) frames))
            "only in frames whose tag had no name yet")
        (is (empty? (filter #(and (get % "flow") (not= (get % "flow") (get % "value"))) frames))
            "each frame's layer drew that frame's text"))
      (finally
        (close-omnibox!)))))

(deftest convert-lives-in-the-picker-alone
  (ensure-page! "Convertee")
  (ensure-tag! "Convertees")
  (open-omnibox!)
  ;; the picker's Convert row keeps its old wording; the list's row (which
  ;; must not appear here) reads "Convert to tag: x"
  (let [convert-row "Convert \"Convertee\" to tag"
        list-convert-row #"^Convert to tag: Convertee"]
    (testing "with the picker up, Convert is its row, not the list's; the list keeps its Create row"
      (type-in-omnibox! "eded #convertee")
      (w/wait-for picker)
      (assert/assert-is-visible (loc/filter (str picker " [role=option]") :has-text convert-row))
      (assert/assert-is-visible (option #"— \"Convertee\" is a page, not a tag$"))
      (assert/assert-have-count (option list-convert-row) 0)
      (assert/assert-have-count (option #"^New tag") 0))

    (testing "on Convert the footer says ↑↓ choose · ↵ convert · Esc keep as text"
      (k/arrow-down)
      (assert/assert-is-visible (loc/filter picker-chosen :has-text convert-row))
      (assert/assert-is-visible (loc/filter picker-keys :has-text "choose"))
      (assert/assert-is-visible (loc/filter picker-keys :has-text "convert"))
      (assert/assert-is-visible (loc/filter picker-keys :has-text "keep as text"))
      (assert/assert-is-hidden (loc/filter picker-keys :has-text "add"))
      (assert/assert-is-hidden (keycap "Tab")))

    ;; (Tab there is the browser's: `tab-without-a-preview-is-the-browsers`)
    (testing "→ on Convert converts nothing: the text field's own →, the caret already at the end"
      (k/arrow-right)
      (util/wait-timeout 200)
      (assert-input-value "eded #convertee")
      (is (= 15 (caret)))
      (assert/assert-is-visible (loc/filter picker-chosen :has-text convert-row))
      (assert/assert-is-visible input)
      (is (nil? (ls-api-call! :editor.getTag "Convertee"))))

    (testing "Esc keeps the text, and Convert doesn't come back into the list, typing on or not"
      (k/esc)
      (w/wait-for-not-visible picker)
      (assert/assert-have-count (str results-list ".is-behind-tag-picker") 0)
      (util/wait-timeout 300)
      (assert-input-value "eded #convertee")
      (assert/assert-is-visible (option #"— \"Convertee\" is a page, not a tag$"))
      (assert/assert-have-count (option list-convert-row) 0)
      (util/press-seq " notes" {:delay 20})
      (assert-input-value "eded #convertee notes")
      (util/wait-timeout 300)
      (assert/assert-have-count (option list-convert-row) 0))

    (testing "a tag alone: while the picker is up, New tag is its row and the list has no Create tag"
      (w/fill input "")
      (type-in-omnibox! "#Qzvnew")
      (w/wait-for picker)
      (assert/assert-is-visible (loc/filter picker-chosen :has-text "New tag"))
      (util/wait-timeout 300)
      (assert/assert-have-count (option #"^New tag:") 0)
      ;; nor after Esc: `esc-turns-down-create-tag-until-the-token-changes`
      (k/esc)
      (w/wait-for-not-visible picker)
      (util/wait-timeout 300)
      (assert/assert-have-count (option #"^New tag:") 0))

    (testing "↵ on Convert converts the page, and its pill takes the tag"
      (w/fill input "")
      (type-in-omnibox! "eded #convertee")
      (w/wait-for picker)
      (k/arrow-down)
      (assert/assert-is-visible (loc/filter picker-chosen :has-text convert-row))
      (k/enter)
      (w/wait-for-not-visible picker)
      (is (wait-until #(some? (ls-api-call! :editor.getTag "Convertee"))))
      (assert/assert-is-visible (loc/filter tag-pill :has-text "#Convertee"))
      (assert/assert-have-count (option list-convert-row) 0)))
  (close-omnibox!))

(deftest esc-turns-down-create-tag-until-the-token-changes
  (open-omnibox!)
  (testing "`#zzq`, Esc (keep as text): the list doesn't offer Create tag in the picker's place"
    (type-in-omnibox! "#zzq")
    (w/wait-for picker)
    (assert/assert-is-visible (loc/filter picker-chosen :has-text "New tag"))
    (k/esc)
    (w/wait-for-not-visible picker)
    (picker-gone!)
    (assert-input-value "#zzq")
    (assert/assert-have-count (str results-list ".is-behind-tag-picker") 0)
    (util/wait-timeout 300)
    (assert/assert-have-count (option #"^New tag:") 0))

  (testing "a letter typed in the token: the name is new, and the list offers Create tag again"
    (util/press-seq "r" {:delay 20})
    (assert-input-value "#zzqr")
    (assert/assert-is-visible (option "New tag: zzqr")))

  (testing "deleted back to `#zzq`: the picker offers New tag again"
    (k/backspace)
    (assert-input-value "#zzq")
    (w/wait-for picker)
    (assert/assert-is-visible (loc/filter picker-chosen :has-text "New tag"))
    (is (empty? (ls-api-call! :editor.getTagsByName "zzq")) "nothing made"))
  (close-omnibox!))

(def ^:private wikidata-api "**/w/api.php**")

(defn- serve-wikidata!
  "Answers the Omnibox's Wikidata (and Commons) requests here, offline: a
  search finds the entity `qid`, `label`, an instance of `type-qid`. With
  `only-query`, a search for anything else is held unanswered in `held`."
  [{:keys [qid label description type-qid only-query held]}]
  (let [search (format "{\"query\":{\"pages\":{\"1\":{\"pageid\":1,\"ns\":0,\"title\":\"%s\",\"index\":1,\"entityterms\":{\"label\":[\"%s\"],\"description\":[\"%s\"]},\"pageprops\":{\"wb-sitelinks\":\"9\",\"wb-claims\":\"9\"}}}}}"
                       qid label description)
        entity (format "{\"entities\":{\"%s\":{\"labels\":{\"en\":{\"value\":\"%s\"}},\"descriptions\":{\"en\":{\"value\":\"%s\"}},\"claims\":{\"P31\":[{\"mainsnak\":{\"datavalue\":{\"value\":{\"id\":\"%s\"}}},\"rank\":\"normal\"}]}}}}"
                       qid label description type-qid)]
    (.route (w/get-page) wikidata-api
            (reify Consumer
              (accept [_ route]
                (let [url (.url (.request route))]
                  (if (and only-query
                           (.contains url "generator=search")
                           (not (.contains url (str "gsrsearch=" (.replace (java.net.URLEncoder/encode ^String only-query "UTF-8") "+" "%20")))))
                    (swap! held conj route)
                    (.fulfill route (doto (Route$FulfillOptions.)
                                    (.setStatus 200)
                                    (.setContentType "application/json")
                                    (.setHeaders {"Access-Control-Allow-Origin" "*"})
                                    (.setBody (cond
                                                (.contains url "generator=search") search
                                                (.contains url "wbgetentities") entity
                                                :else "{}")))))))))))

(defn- import-from-web!
  "Searches `label` and picks its \"From Web\" row (named by the label and
  its description)."
  [label description]
  (open-omnibox!)
  (w/fill input label)
  (w/click (option (str label " — " description)))
  (w/wait-for (main-page-title label))
  (w/wait-for-not-visible input))

(deftest from-web-import-leaves-a-page-of-its-type-a-page
  (testing "importing a person from the web, \"Person\" a page, makes no tag Person beside the page"
    (ensure-page! "Person")
    (is (nil? (ls-api-call! :editor.getTag "Person")) "Person is a page, not a tag")
    (serve-wikidata! {:qid "Q990001" :label "Zed Quasar" :description "imaginary physicist" :type-qid "Q5"})
    (try
      (import-from-web! "Zed Quasar" "imaginary physicist")
      (is (some? (ls-api-call! :editor.getPage "Zed Quasar")))
      (is (empty? (ls-api-call! :editor.getTagsByName "Person")) "no tag of that name was made")
      (is (nil? (ls-api-call! :editor.getTag "Person")) "Person is still a page")
      (is (some? (ls-api-call! :editor.getPage "Person")))
      (finally
        (.unroute (w/get-page) wikidata-api)))))

(deftest from-web-import-leaves-an-unloaded-page-of-its-type-a-page
  (testing "importing a film from the web, \"Film\" a page the main thread doesn't hold, makes no tag Film"
    (ensure-page! "Film")
    ;; after a reload the main thread holds the 15 pages updated last (and
    ;; every tag and property): newer pages push Film out
    (doseq [i (range 16)]
      (ls-api-call! :editor.createPage (str "Newer page " i)))
    (settings/refresh-test-env!)
    (is (nil? (ls-api-call! :editor.getTag "Film")) "Film is a page, not a tag")
    (serve-wikidata! {:qid "Q990004" :label "Zq Moving Picture" :description "imaginary film" :type-qid "Q11424"})
    (try
      (import-from-web! "Zq Moving Picture" "imaginary film")
      (is (empty? (ls-api-call! :editor.getTagsByName "Film")) "no tag of that name was made")
      (is (some? (ls-api-call! :editor.getPage "Film")))
      (finally
        (.unroute (w/get-page) wikidata-api)))))

(deftest from-web-import-leaves-a-page-named-like-a-property-a-page
  (testing "importing a magazine from the web, \"Magazine\" a page the main thread doesn't hold and a property it does, makes no tag Magazine"
    (ensure-page! "Magazine")
    ;; the main thread holds every property: one of that name must not stand in for the page
    (ls-api-call! :editor.upsertProperty "Magazine" {:type "default"})
    (is (= 2 (count (ls-api-call! :datascript_query "[:find [?e ...] :where [?e :block/name \"magazine\"]]")))
        "a page and a property named Magazine")
    (doseq [i (range 16)]
      (ls-api-call! :editor.createPage (str "Newest page " i)))
    (settings/refresh-test-env!)
    (serve-wikidata! {:qid "Q990005" :label "Zq Gazette" :description "imaginary magazine" :type-qid "Q41298"})
    (try
      (import-from-web! "Zq Gazette" "imaginary magazine")
      (is (empty? (ls-api-call! :editor.getTagsByName "Magazine")) "no tag of that name was made")
      (is (some? (ls-api-call! :editor.getPage "Magazine")))
      (finally
        (.unroute (w/get-page) wikidata-api)))))

(deftest from-web-import-tags-the-page-with-its-type
  (testing "importing a book from the web, no page \"Book\" there, tags it with a new tag Book"
    (is (nil? (ls-api-call! :editor.getPage "Book")))
    (serve-wikidata! {:qid "Q990002" :label "Quasar Almanac" :description "imaginary almanac" :type-qid "Q571"})
    (try
      (import-from-web! "Quasar Almanac" "imaginary almanac")
      (is (some? (ls-api-call! :editor.getTag "Book")))
      (is (contains? (tag-object-titles "Book") "Quasar Almanac"))
      (finally
        (.unroute (w/get-page) wikidata-api)))))

(deftest from-web-rows-go-with-the-text-they-were-found-for
  (testing "retyped, the web rows found for the text before aren't shown (nor taken by ↵) while the new search is out"
    (let [held (atom [])]
      (serve-wikidata! {:qid "Q990003" :label "Zq Stale Comet" :description "imaginary comet"
                        :type-qid "Q571" :only-query "Zq Stale Comet" :held held})
      (try
        (open-omnibox!)
        (w/fill input "Zq Stale Comet")
        (assert/assert-is-visible (option "Zq Stale Comet — imaginary comet"))
        (w/fill input "Zq Other Text")
        (assert/assert-is-visible (option "New page: Zq Other Text" {:selected? true}))
        ;; the search for the new text is held: only the text decides
        (util/wait-timeout 1000)
        (is (seq @held) "the new search went out and is still unanswered")
        (is (not (w/visible? (option #"imaginary comet"))))
        (finally
          (close-omnibox!)
          (doseq [route @held] (.abort route))
          (.unroute (w/get-page) wikidata-api))))))

(defn- key-down!
  "A synthetic → keydown on the input, `init` (JS) added to its init. It
   reaches the Omnibox's handlers but moves no caret. True when nothing
   prevented its default, i.e. the Omnibox left it to the text field."
  [init]
  (w/eval-js (str "document.querySelector('.cp__cmdk-search-input').dispatchEvent("
                  "new KeyboardEvent('keydown', Object.assign("
                  "{key: 'ArrowRight', code: 'ArrowRight', bubbles: true, cancelable: true}, "
                  init ")))")))

(defn- type-fresh!
  [text]
  (w/fill input "")
  (type-in-omnibox! text)
  (w/wait-for picker))

(deftest arrow-right-takes-the-tag-only-from-its-preview
  (ensure-tag! "Lecture")
  (open-omnibox!)

  (testing "the preview shows at the end of the input: → adds the tag, says so, caret after the pill"
    (type-fresh! "Guard #lectu")
    (assert/assert-is-visible ".cp__cmdk-tag-ghost")
    (k/arrow-right)
    (w/wait-for-not-visible picker)
    (assert-input-value "Guard #Lecture ")
    (is (= 15 (caret)))
    (.hasText (assert/assert-that (w/-query status)) "Lecture tag added"))

  (testing "text after the tag: no preview, → moves the caret"
    ;; ⌫ inside a token opens the picker for it
    (w/fill input "Guard #lectux notes")
    (k/press "End")
    (dotimes [_ 6] (k/arrow-left))
    (is (wait-until #(= 13 (caret))))
    (k/backspace)
    (w/wait-for picker)
    (assert-input-value "Guard #lectu notes")
    (assert/assert-is-hidden ".cp__cmdk-tag-ghost")
    (k/arrow-right)
    (is (wait-until #(= 13 (caret))))
    (assert-input-value "Guard #lectu notes"))

  (testing "a selection: → collapses it"
    (type-fresh! "Guard #lectu")
    (k/press "Shift+ArrowLeft")
    (is (wait-until #(= [11 12] (w/eval-js "(() => { const el = document.querySelector('.cp__cmdk-search-input'); return [el.selectionStart, el.selectionEnd]; })()"))))
    (k/arrow-right)
    (is (wait-until #(= [12 12] (w/eval-js "(() => { const el = document.querySelector('.cp__cmdk-search-input'); return [el.selectionStart, el.selectionEnd]; })()"))))
    (assert-input-value "Guard #lectu"))

  (testing "⇧→ and Ctrl→ keep their own meaning, even with the preview showing"
    (type-fresh! "Guard #lectu")
    (k/press "Shift+ArrowRight")
    (k/press "Control+ArrowRight")
    (assert-input-value "Guard #lectu")
    (assert/assert-is-visible picker))

  (testing "a held → (a repeat) is left to the text field; a fresh one would take it"
    (type-fresh! "Guard #lectu")
    (is (true? (key-down! "{repeat: true}")))
    (assert-input-value "Guard #lectu")
    (is (false? (key-down! "{}")))
    (assert-input-value "Guard #Lecture "))

  (testing "while an IME composes, → is the IME's"
    (type-fresh! "Guard #lectu")
    (is (true? (key-down! "{isComposing: true}")))
    (is (true? (key-down! "{keyCode: 229}")))
    (assert-input-value "Guard #lectu"))

  (testing "right to left, → is the text field's; Tab still takes the tag"
    (type-fresh! "Guard #lectu")
    (w/eval-js "document.querySelector('.cp__cmdk-search-input').dir = 'rtl'")
    (k/arrow-right)
    (assert-input-value "Guard #lectu")
    (k/press "End")
    (k/tab)
    (assert-input-value "Guard #Lecture ")
    (w/eval-js "document.querySelector('.cp__cmdk-search-input').dir = ''"))
  (close-omnibox!))

(deftest tab-and-arrow-right-take-the-ghost-before-closing-brackets
  (ensure-tag! "Fall 2026")
  (open-omnibox!)
  (doseq [[key-name press!] [["↵" k/enter] ["→" k/arrow-right] ["Tab" k/tab]]]
    (testing (str "#[[fall|]]: " key-name " takes the ghost the pill shows before the brackets the input has")
      (w/fill input "")
      (type-in-omnibox! "Notes #[[fall")
      (assert-input-value "Notes #[[fall]]")
      (is (= 13 (caret)))
      (assert/assert-is-visible (loc/filter ghost :has-text "2026"))
      (assert/assert-is-visible (keycap "Tab"))
      (press!)
      (w/wait-for-not-visible picker)
      (assert-input-value "Notes #[[Fall 2026]] ")
      (is (= 21 (caret)))
      (assert/assert-is-visible (loc/filter tag-pill :has-text "Fall 2026"))
      (.hasText (assert/assert-that (w/-query status)) "Fall 2026 tag added")))
  (close-omnibox!))

(defn- pill-geometry
  "The pill drawn for the token at `start` (the copy over it while it has a
   slot): its box from the input's top, where it is on the page, the
   input's line-height, and the pill's first glyph's top less that of the
   text before it on the line (0: the same baseline, the font being the
   same)."
  [start]
  (json/read-value
   (w/eval-js (str "((start) => {
      const token = document.querySelector(`.cp__cmdk-tag-layer [data-token-start=\"${start}\"]`);
      const pill = token.querySelector(':scope > .cp__cmdk-tag-slot-pill') || token;
      const glyphTop = root => {
        const w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        for (let n = w.nextNode(); n; n = w.nextNode()) {
          if (n.data.trim().length && !n.parentElement.closest('.cp__cmdk-tag-typed')) {
            const r = document.createRange(); r.setStart(n, 0); r.setEnd(n, 1); return r.getBoundingClientRect().top;
          }
        }
      };
      const before = token.parentElement.firstElementChild;
      const b = pill.getBoundingClientRect();
      const input = document.querySelector('.cp__cmdk-search-input');
      const top = input.getBoundingClientRect().top;
      return JSON.stringify({top: +(b.top - top).toFixed(2), height: +b.height.toFixed(2),
                             lineHeight: parseFloat(getComputedStyle(input).lineHeight),
                             x: b.left, y: b.top, width: b.width,
                             baseline: +(glyphTop(pill) - glyphTop(before)).toFixed(2)});
    })(" start ")"))
   json/keyword-keys-object-mapper))

(defn- painted-extent
  "The rows the pill at `start` paints (its fill and ring, or its dashed
   outline), in px from the input's top: where its paint starts, and how
   tall it is. Taken from a screenshot of the pill and a few px around it,
   the picker hidden for it (it hangs just under the pill)."
  [start]
  (let [{:keys [x y width height top]} (pill-geometry start)
        margin 8
        page (w/get-page)
        _ (w/eval-js "(() => { const s = document.createElement('style'); s.id = 'e2e-no-picker';
                        s.textContent = '[data-radix-popper-content-wrapper]:has([data-cmdk-tag-picker]) { visibility: hidden !important; }';
                        document.head.append(s); })()")
        _ (util/wait-timeout 100)
        png (.screenshot page (doto (Page$ScreenshotOptions.)
                                (.setClip (- x margin) (- y margin) (+ width (* 2 margin)) (+ height (* 2 margin)))))
        _ (w/eval-js "document.getElementById('e2e-no-picker').remove()")
        img (ImageIO/read (ByteArrayInputStream. png))
        scale (/ (.getHeight img) (+ height (* 2 margin)))
        ground (.getRGB img 0 0)
        differs? (fn [rgb] (some #(> (Math/abs (- (bit-and (bit-shift-right rgb %) 0xff)
                                                  (bit-and (bit-shift-right ground %) 0xff)))
                                     2)
                                 [0 8 16]))
        rows (filter (fn [row] (some #(differs? (.getRGB img % row)) (range (.getWidth img))))
                     (range (.getHeight img)))]
    {:top (double (+ (- top margin) (/ (first rows) scale)))
     :height (double (/ (inc (- (last rows) (first rows))) scale))}))

(defn- clear-omnibox!
  []
  (.focus (w/-query input))
  (k/press "ControlOrMeta+a")
  (k/backspace)
  (assert-input-value ""))

(deftest the-tag-pill-keeps-one-height
  (doseq [tag ["Idea" "Igloo"]] (ensure-tag! tag))
  (open-omnibox!)
  (let [states [["the placeholder" #(type-in-omnibox! "Pill #") tag-hint]
                ["a ghost" #(type-in-omnibox! "Pill #ide") ghost]
                ["typed text" #(type-in-omnibox! "Pill #iiis") nil]
                ["a descender" #(type-in-omnibox! "Pill #iig") nil]
                ["a descender and a ghost" #(type-in-omnibox! "Pill #igl") ghost]
                ["a cap" #(type-in-omnibox! "Pill #III") nil]
                ["a cap and a ghost" #(type-in-omnibox! "Pill #Igl") ghost]
                ["⌫ back to the placeholder" #(do (type-in-omnibox! "Pill #ig") (k/backspace) (k/backspace)) tag-hint]
                ["the tag ↵ adds" #(do (type-in-omnibox! "Pill #ide") (w/wait-for picker) (k/enter)) nil]
                ["the tag Tab adds" #(do (type-in-omnibox! "Pill #igl") (w/wait-for ghost) (k/press "Tab")) nil]
                ["the tag → adds" #(do (type-in-omnibox! "Pill #ide") (w/wait-for ghost) (k/press "ArrowRight")) nil]
                ["a new tag, kept" #(do (type-in-omnibox! "Pill #iig") (k/press "Space")) nil]]
        measured (doall
                  (for [[label type! shows] states]
                    (do (clear-omnibox!)
                        (type!)
                        (when shows (w/wait-for shows))
                        (util/wait-timeout 300)
                        (let [{:keys [top height lineHeight baseline]} (pill-geometry 5)]
                          {:label label :box [(double top) (double height)] :line-height (double lineHeight)
                           :baseline (double baseline) :painted (painted-extent 5)}))))
        [first-state] measured]
    (testing "the pill is one chip, the input's line box (1lh) tall, in every state"
      (is (= (:line-height first-state) (second (:box first-state))) (pr-str first-state))
      (doseq [{:keys [label box]} measured]
        (is (= (:box first-state) box) label)))
    (testing "and paints the same rows (its outline or its fill and ring) to the pixel"
      (doseq [{:keys [label painted]} measured]
        (is (= (:painted first-state) painted) label)))
    (testing "its text, typed, ghost or placeholder, on the line's baseline"
      (doseq [{:keys [label baseline]} measured]
        (is (zero? baseline) label)))
    (println "pill per state (box [top height], painted {top height}, from the input's top):")
    (doseq [{:keys [label box painted]} measured]
      (println " " label box painted)))
  (close-omnibox!))

(defn- tab-down!
  "A synthetic Tab keydown on the input, `init` (JS) added to its init. It
   reaches the Omnibox's handlers but moves no focus. True when nothing
   prevented its default, i.e. the Omnibox left it to the browser."
  [init]
  (w/eval-js (str "document.querySelector('.cp__cmdk-search-input').dispatchEvent("
                  "new KeyboardEvent('keydown', Object.assign("
                  "{key: 'Tab', code: 'Tab', bubbles: true, cancelable: true}, "
                  init ")))")))

(defn- input-focused?
  []
  (w/eval-js "document.activeElement === document.querySelector('.cp__cmdk-search-input')"))

(defn- assert-tab-leaves-the-input
  "A real Tab: the browser moves the focus on, out of the input, the text
   as it was; the picker closes. The focus is put back after."
  [value]
  (k/tab)
  (is (wait-until #(false? (input-focused?))) "Tab moved the focus out of the input")
  (assert-input-value value)
  (w/wait-for-not-visible picker)
  (.focus (w/-query input)))

(deftest tab-without-a-preview-is-the-browsers
  (ensure-tag! "Lecture")
  (ensure-page! "Tabconvertee")
  (open-omnibox!)

  (testing "New tag (`#zzq`): Tab isn't the picker's, the browser moves the focus on, nothing is made"
    (type-fresh! "Keys #zzq")
    (assert/assert-is-visible (loc/filter picker-chosen :has-text "New tag"))
    (is (true? (tab-down! "{}")))
    (assert-input-value "Keys #zzq")
    (assert-tab-leaves-the-input "Keys #zzq")
    (is (empty? (ls-api-call! :editor.getTagsByName "zzq"))))

  (testing "Convert: the same, and nothing is converted"
    (type-fresh! "Keys #tabconvertee")
    (assert/assert-is-visible (loc/filter (str picker " [role=option]") :has-text "Convert"))
    (when-not (w/visible? (loc/filter picker-chosen :has-text "Convert"))
      (k/arrow-down))
    (assert/assert-is-visible (loc/filter picker-chosen :has-text "Convert"))
    (is (true? (tab-down! "{}")))
    (assert-tab-leaves-the-input "Keys #tabconvertee")
    (is (nil? (ls-api-call! :editor.getTag "Tabconvertee"))))

  (testing "the caret back in the text: no preview, Tab is the browser's, the caret stays"
    (type-fresh! "Keys #lect")
    (k/arrow-left)
    (is (wait-until #(= 9 (caret))))
    (assert/assert-is-hidden ".cp__cmdk-tag-ghost")
    (is (true? (tab-down! "{}")))
    (is (= 9 (caret)))
    (assert-input-value "Keys #lect")
    (assert-tab-leaves-the-input "Keys #lect"))

  (testing "a selection: no preview to take, Tab is the browser's"
    (type-fresh! "Keys #lectu")
    (k/press "Shift+ArrowLeft")
    (is (wait-until #(= [10 11] (w/eval-js "(() => { const el = document.querySelector('.cp__cmdk-search-input'); return [el.selectionStart, el.selectionEnd]; })()"))))
    (is (true? (tab-down! "{}")))
    (assert-input-value "Keys #lectu"))

  (testing "⇧Tab, even with the preview showing, is the browser's"
    (type-fresh! "Keys #lectu")
    (assert/assert-is-visible ".cp__cmdk-tag-ghost")
    (is (true? (tab-down! "{shiftKey: true}")))
    (assert-input-value "Keys #lectu"))

  (testing "with the preview showing Tab is the picker's: it takes the tag"
    (type-fresh! "Keys #lectu")
    (assert/assert-is-visible ".cp__cmdk-tag-ghost")
    (is (false? (tab-down! "{}")))
    (assert-input-value "Keys #Lecture ")
    (is (input-focused?)))
  (close-omnibox!))

(defn- footer-says
  "The picker footer's words and keys, each hint as `keys words`, the keys
   by name (↑ ↓ ↵ Tab Esc, whatever glyphs the platform draws) joined with
   \" · \"."
  []
  (w/eval-js
   "(() => {
      const name = k => ({'⏎': '↵', '↩': '↵', 'Enter': '↵', 'Return': '↵', '⇥': 'Tab'})[k] || k;
      return [...document.querySelectorAll('[data-cmdk-tag-picker] .cp__cmdk-tag-picker-key')].map(hint => {
        const keys = [...hint.querySelectorAll('kbd')].map(k => name(k.innerText.trim())).filter(Boolean);
        const clone = hint.cloneNode(true);
        clone.querySelectorAll('kbd').forEach(k => k.remove());
        return (keys.join(' ') + ' ' + clone.innerText.replace(/\\s+/g, ' ').trim()).trim();
      }).join(' · ');
    })()"))

(deftest an-exact-tag-is-added-by-enter-like-any-pick
  ;; tags of their own: tests here share one graph, and
  ;; `a-page-becomes-a-tag-only-through-its-convert-row` needs Research a page
  (doseq [tag ["Fieldnotes" "Fieldwork" "Fieldwork log"]] (ensure-tag! tag))
  (open-omnibox!)
  (testing "the token typed out as an existing tag (`#Fieldnotes`): its row is chosen, the footer says ↵ adds it (no Tab: nothing to complete), and the Omnibox recedes, footer and ↵ button too"
    (type-in-omnibox! "Exact930 #Fieldnotes")
    (w/wait-for picker)
    (assert/assert-is-visible (loc/filter picker-chosen :has-text "Fieldnotes"))
    (assert/assert-have-count ".cp__cmdk-tag-ghost" 0)
    (is (= "↵ add · Esc keep as text" (footer-says)))
    (assert/assert-is-hidden (keycap "Tab"))
    (assert-recedes true))

  (testing "↵ adds it, as a pick: the pill is written, the picker closes, no page is made, and the Omnibox is back, its ↵ button too"
    (k/enter)
    (w/wait-for-not-visible picker)
    (assert-input-value "Exact930 #Fieldnotes ")
    (is (= 21 (caret)))
    (assert/assert-is-visible (loc/filter tag-pill :has-text "#Fieldnotes"))
    (.hasText (assert/assert-that (w/-query status)) "Fieldnotes tag added")
    (assert/assert-is-visible input)
    (util/wait-timeout 500)
    (is (nil? (ls-api-call! :editor.getPage "Exact930")) "the first ↵ made no page")
    (assert-recedes false))

  (testing "the next ↵ is the Omnibox's: it creates the page, tagged"
    (assert/assert-is-visible (option "New page: Exact930 #Fieldnotes" {:selected? true}))
    (picker-gone!)
    (k/enter)
    (w/wait-for (create-dialog-title "Exact930"))
    (is (contains? (tag-object-titles "Fieldnotes") "Exact930"))
    (k/esc)
    (w/wait-for-not-visible create-dialog))

  (testing "with more rows (`#Fieldwork`, and Fieldwork log): the footer says ↑↓ choose too, and ↵ adds the exact one"
    (open-omnibox!)
    (type-in-omnibox! "Exact931 #Fieldwork")
    (w/wait-for picker)
    (is (= "Fieldwork" (chosen-title)))
    (is (= "↑ ↓ choose · ↵ add · Esc keep as text" (footer-says)))
    (k/enter)
    (w/wait-for-not-visible picker)
    (assert-input-value "Exact931 #Fieldwork ")
    (util/wait-timeout 500)
    (is (nil? (ls-api-call! :editor.getPage "Exact931")))
    (assert-recedes false))
  (close-omnibox!))

(defn- assert-first-enter-ran-no-omnibox-row
  "After the picker's ↵: the Omnibox is still up, no page `title` was made
  and no tag page opened (a built-in's Configure), the list is back."
  [title]
  (assert/assert-is-visible input)
  (util/wait-timeout 500)
  (assert/assert-is-visible input)
  (assert/assert-have-count (str create-dialog " div[data-testid='page title']") 0)
  (when title
    (is (nil? (ls-api-call! :editor.getPage title)) (str "no page " title)))
  (assert-recedes false))

(deftest no-enter-runs-an-omnibox-row-while-the-picker-shows
  ;; names of their own: tests here share one graph
  (ensure-tag! "Pumice")
  (when-not (ls-api-call! :editor.getPage "Basalt")
    (ls-api-call! :editor.createPage "Basalt" nil {:redirect false}))
  ;; Every state the picker shows in. (No row is ever unchosen: with rows,
  ;; one is chosen. Without rows and without a built-in's message, it
  ;; doesn't show: ↵ is the Omnibox's then, as its ↵ button says.)
  (doseq [{:keys [state typed says after page tag]}
          [{:state "an existing tag typed out in full: its row is chosen, and ↵ adds it"
            :typed "Est930 #Pumice" :says "↵ add · Esc keep as text"
            :after "Est930 #Pumice " :page "Est930" :tag "Pumice"}
           {:state "an existing tag part typed: its row is chosen, its completion grey, and ↵ adds it"
            :typed "Est931 #Pum" :says "↑ ↓ choose · ↵ Tab add · Esc keep as text"
            :after "Est931 #Pumice " :page "Est931" :tag "Pumice"}
           {:state "a new tag: New tag is chosen, and ↵ makes it"
            :typed "Est932 #Vellum" :says "↵ create · Esc keep as text"
            :after "Est932 #Vellum " :page "Est932" :tag "Vellum"}
           {:state "a page that can be a tag: Convert is chosen, and ↵ converts it"
            :typed "Est933 #Basalt" :says "↵ convert · Esc keep as text"
            :after "Est933 #Basalt " :page "Est933" :tag "Basalt"}
           {:state "a built-in tag: its message alone, no row, and ↵ keeps the text, as Esc"
            :typed "#Journal" :says "↵ Esc keep as text"
            :after "#Journal" :page "Journal"}]]
    (testing state
      (open-omnibox!)
      (type-in-omnibox! typed)
      (w/wait-for picker)
      (is (= says (footer-says)))
      (assert-recedes true)

      (testing "— the first ↵ is the picker's: it runs no Omnibox row, and the picker closes, the Omnibox back"
        (k/enter)
        (w/wait-for-not-visible picker)
        (assert-input-value after)
        (assert-first-enter-ran-no-omnibox-row (when tag page)))

      (testing "— the next ↵ is the Omnibox's"
        (picker-gone!)
        (k/enter)
        (w/wait-for (create-dialog-title page))
        (if tag
          (is (contains? (tag-object-titles tag) page) (str page " tagged " tag))
          (is (some? (ls-api-call! :editor.getTag page)) "Configure opens the tag"))
        (k/esc)
        (w/wait-for-not-visible create-dialog)))))

(defn- enter-down!
  "A synthetic ↵ keydown on the input, `init` (JS) added to its init. True
   when nothing prevented its default."
  [init]
  (w/eval-js (str "document.querySelector('.cp__cmdk-search-input').dispatchEvent("
                  "new KeyboardEvent('keydown', Object.assign("
                  "{key: 'Enter', code: 'Enter', bubbles: true, cancelable: true}, "
                  init ")))")))

(deftest enter-held-modified-or-while-the-picker-fades-is-still-the-pickers
  (ensure-tag! "Pumice")
  (testing "⇧↵ and ⌘↵ (Ctrl↵) do as ↵ does: the message closes, the text kept, nothing opens in the sidebar"
    (doseq [chord ["Shift+Enter" "Control+Enter" "Meta+Enter" "Alt+Enter"]]
      (open-omnibox!)
      (type-in-omnibox! "#Journal")
      (w/wait-for picker)
      (k/press chord)
      (w/wait-for-not-visible picker)
      (assert-input-value "#Journal")
      (assert-first-enter-ran-no-omnibox-row nil)
      (assert/assert-is-hidden "#right-sidebar .cp__cmdk-search-input")
      (close-omnibox!)))

  (testing "⇧↵ on a chosen tag adds it, as ↵ does, and makes no page"
    (open-omnibox!)
    (type-in-omnibox! "Est934 #Pumice")
    (w/wait-for picker)
    (k/press "Shift+Enter")
    (w/wait-for-not-visible picker)
    (assert-input-value "Est934 #Pumice ")
    (assert-first-enter-ran-no-omnibox-row "Est934")
    (close-omnibox!))

  (testing "a ↵ held on from the picker's (key repeat) is the picker's too: no page; let go, the next ↵ is the Omnibox's"
    (open-omnibox!)
    (type-in-omnibox! "Est935 #Pumice")
    (w/wait-for picker)
    (let [keyboard (.keyboard (w/get-page))]
      (.down keyboard "Enter")
      (picker-gone!)
      ;; repeats (Playwright sends a key already down as a repeat)
      (.down keyboard "Enter")
      (.down keyboard "Enter")
      (.up keyboard "Enter"))
    (assert-input-value "Est935 #Pumice ")
    (assert-first-enter-ran-no-omnibox-row "Est935")
    (k/enter)
    (w/wait-for (create-dialog-title "Est935"))
    (k/esc)
    (w/wait-for-not-visible create-dialog))

  (testing "closed (Esc), its copy still fading out: ↵ is the picker's and does nothing; once it's gone, the Omnibox's"
    (open-omnibox!)
    (type-in-omnibox! "Est936 #Pumice")
    (w/wait-for picker)
    ;; a slow fade, to press ↵ in it
    (w/eval-js "(() => { const s = document.createElement('style'); s.id = 'slow-picker-exit'; s.textContent = '[data-cmdk-tag-picker-exit] { animation-duration: 10s !important; }'; document.head.appendChild(s); })()")
    (k/esc)
    (w/wait-for-not-visible picker)
    (assert/assert-have-count "[data-cmdk-tag-picker-exit]" 1)
    (k/enter)
    (assert-input-value "Est936 #Pumice")
    (assert-first-enter-ran-no-omnibox-row "Est936")
    (assert/assert-have-count "[data-cmdk-tag-picker-exit]" 1)
    (w/eval-js "document.getElementById('slow-picker-exit').remove()")
    (picker-gone!)
    (k/enter)
    (w/wait-for (create-dialog-title "Est936"))
    (is (contains? (tag-object-titles "Pumice") "Est936"))
    (k/esc)
    (w/wait-for-not-visible create-dialog))

  (testing "an IME's ↵ commits its composition: the picker leaves it alone (not prevented) and stays, and no row runs"
    (open-omnibox!)
    (type-in-omnibox! "Est937 #Pum")
    (w/wait-for picker)
    (is (true? (enter-down! "{isComposing: true}")) "left to the IME")
    (util/wait-timeout 300)
    (assert/assert-is-visible picker)
    (assert-input-value "Est937 #Pum")
    (is (nil? (ls-api-call! :editor.getPage "Est937")))
    (close-omnibox!)))

(defn- row-tones
  "The highlighted row's text as its label (slate-12) and value (slate-11)."
  []
  (w/eval-js "(() => {
     const row = document.querySelector('[data-cmdk-item][data-highlighted] .cp__cmdk-item-main-text');
     return [row.querySelector('.text-gray-12').textContent, row.querySelector('.text-gray-11').textContent];
   })()"))

(deftest new-and-open-rows-share-one-copy-rule
  ;; `w/fill` puts the text in at once, so no picker opens over the rows
  (testing "a new page: the label, then the typed name in curly quotes a tone lighter, no details"
    (open-omnibox!)
    (w/fill input "Copy941")
    (.hasText (assert/assert-that (w/-query (str highlighted-row " .cp__cmdk-item-main-text"))) "New page: “Copy941”")
    (is (= ["New page:" "“Copy941”"] (row-tones)))
    ;; named as the picker names its New tag row: the name unquoted
    (assert/assert-is-visible (option "New page: Copy941" {:selected? true}))
    (close-omnibox!))

  (testing "a new tag, the same"
    (open-omnibox!)
    (w/fill input "#Copytag941")
    (.hasText (assert/assert-that (w/-query (str highlighted-row " .cp__cmdk-item-main-text"))) "New tag: “Copytag941”")
    (is (= ["New tag:" "“Copytag941”"] (row-tones)))
    (assert/assert-is-visible (option "New tag: Copytag941" {:selected? true}))
    (close-omnibox!))

  (testing "a tag the page makes too is the details: an em dash, then what it also does"
    (open-omnibox!)
    (w/fill input "Copy942 #Copytag942")
    (.hasText (assert/assert-that (w/-query (str highlighted-row " .cp__cmdk-item-main-text")))
              "New page: “Copy942” — also creates tag #Copytag942")
    (assert/assert-have-count (str highlighted-row " .page-tag-suffix") 0)
    (assert/assert-is-visible (option "New page: Copy942 — also creates tag #Copytag942" {:selected? true}))
    (close-omnibox!))

  (testing "the picker's New tag row reads the same, and is named as it reads"
    (open-omnibox!)
    (type-in-omnibox! "Copy942 #Copytag942")
    (w/wait-for picker)
    ;; drawn "New tag:" “Copytag942” (a gap, not a space, between), and
    ;; named as it reads
    (assert/assert-is-visible (loc/filter (str picker-chosen "[aria-label='New tag: Copytag942']")
                                          :has-text "“Copytag942”"))
    (close-omnibox!))

  (testing "an existing page opens as itself, unquoted, its tags after it with no em dash"
    (ensure-tag! "Lecture")
    (ensure-tag! "Copyproject")
    (when-not (ls-api-call! :editor.getPage "Copy943")
      (ls-api-call! :editor.createPage "Copy943"))
    (ls-api-call! :editor.addBlockTag "Copy943" "Copyproject")
    (open-omnibox!)
    (w/fill input "Copy943 #Lecture")
    (assert/assert-is-visible (option "Open page: Copy943 #Copyproject" {:selected? true}))
    (is (= ["Open page:" "Copy943"] (row-tones)))
    (assert-row-tags highlighted-row "#Copyproject")
    (close-omnibox!))

  (testing "an existing tag typed alone: Configure tag:, then the tag as a tag, no em dash"
    (ensure-tag! "Lecture")
    (open-omnibox!)
    (w/fill input "#Lecture")
    (.hasText (assert/assert-that (w/-query (str highlighted-row " .cp__cmdk-item-main-text")))
              "Configure tag: #Lecture")
    (is (= ["Configure tag:" "#Lecture"] (row-tones)))
    (assert/assert-is-visible (option "Configure tag: #Lecture" {:selected? true}))
    (assert/assert-is-visible (str highlighted-row " .cp__cmdk-item-main-text .cp__cmdk-tag.is-tag"))
    (close-omnibox!))

  (testing "a page typed as a tag: Convert to tag:, then the page's title unquoted, a tone lighter"
    (ensure-page! "Copy944")
    (open-omnibox!)
    (w/fill input "#Copy944")
    ;; the row reads as its accessible name does
    (.hasText (assert/assert-that (w/-query (str highlighted-row " .cp__cmdk-item-main-text")))
              "Convert to tag: Copy944")
    (is (= ["Convert to tag:" "Copy944"] (row-tones)))
    (assert/assert-is-visible (option "Convert to tag: Copy944" {:selected? true}))
    (close-omnibox!)))

(defn- assert-input-attr
  [attr value]
  (.hasAttribute (assert/assert-that (w/-query input)) ^String attr ^String value))

(deftest the-rows-behind-the-picker-are-disabled-and-the-input-is-the-pickers
  (ensure-tag! "Lecture")
  (open-omnibox!)
  (testing "the input is the combobox of the Omnibox's list, its highlighted row the active descendant"
    (type-in-omnibox! "Disabled951")
    (let [row (option "New page: Disabled951" {:selected? true})]
      (assert/assert-is-visible row)
      (assert-input-attr "role" "combobox")
      (assert-input-attr "aria-expanded" "true")
      (assert-input-attr "aria-controls" (.getAttribute (results-listbox) "id"))
      (assert-input-attr "aria-activedescendant" (.getAttribute row "id"))
      (assert/assert-have-count (str results-list " [role=option][aria-disabled]") 0)))

  (testing "while the picker is up every row behind it is disabled and none selected, and the input is the picker's combobox"
    (type-in-omnibox! " #lec")
    (w/wait-for picker)
    (assert-recedes true)
    ;; still named as they read
    (assert/assert-is-visible (option "New page: Disabled951 #lec"))
    (is (pos? (count (w/query (str results-list " [role=option][aria-disabled=true]")))))
    (assert/assert-have-count (str results-list " [role=option]:not([aria-disabled=true])") 0)
    (assert/assert-have-count (str results-list " [role=option][aria-selected=true]") 0)
    (assert-input-attr "aria-expanded" "true")
    (assert-input-attr "aria-controls" (.getAttribute (w/-query (str picker " [role=listbox]")) "id"))
    (assert-input-attr "aria-activedescendant" (.getAttribute (w/-query picker-chosen) "id")))

  (testing "a pick: the rows come back, and the input is the list's combobox again"
    (k/enter)
    (picker-gone!)
    (assert-recedes false)
    (assert/assert-have-count (str results-list " [role=option][aria-disabled]") 0)
    (let [row (option "New page: Disabled951 #Lecture" {:selected? true})]
      (assert/assert-is-visible row)
      (assert-input-attr "aria-controls" (.getAttribute (results-listbox) "id"))
      (assert-input-attr "aria-activedescendant" (.getAttribute row "id"))))
  (close-omnibox!))
