(ns logseq.e2e.tag-dialog-add-property-basic-test
  "Add property in the tag dialog the Omnibox turns into for a new tag, on
  laptop-size windows: its combobox opens below the row, never over the
  dialog's title or rows and within the dialog's body; a new property's
  toolbar sits on a row of its own, the row it adds (its band), from the
  first frame it shows; and the property lands where the toolbar was."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest testing is use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.util :as util]
            [wally.main :as w]))

(use-fixtures :once fixtures/open-page)
(use-fixtures :each fixtures/new-logseq-page fixtures/validate-graph)

(def ^:private dialog "div[role='dialog'].ls-dialog-cmdk")
(def ^:private add-button (str dialog " .ls-new-property .jtrigger"))
(def ^:private picker "[data-cmdk-tag-picker]")
(def ^:private popup
  "The Add property combobox, and later the new property's toolbar."
  "[data-radix-popper-content-wrapper] > .ui__dropdown-menu-content:has(.ls-property-dialog)")
(def ^:private combobox-input (str popup " input.cp__select-input"))
(def ^:private type-bar (str popup " .ls-property-add.is-toolbar"))

(defn- with-viewport
  [width height f]
  (let [page (w/get-page)
        size (.viewportSize page)]
    (.setViewportSize page width height)
    (try
      (f)
      (finally
        (.setViewportSize page (.-width size) (.-height size))))))

(defn- create-tag-with-properties!
  [tag properties]
  (w/eval-js
   "async ([tag, properties]) => {
      await logseq.api.create_tag(tag, {tagProperties: properties.map(name => ({name, schema: {type: 'default'}}))});
    }"
   [tag properties]))

(defn- open-new-tag-dialog!
  "Cmd K, `#tag`, ↵ for the picker's New tag, ↵ to create it: the Omnibox
  turns into the new tag's dialog."
  [tag]
  (util/search "")
  (.focus (w/-query ".cp__cmdk-search-input"))
  (util/press-seq (str "#" tag) {:delay 20})
  (w/wait-for (str picker " [role=option][aria-selected=true]:has-text('New tag')"))
  (k/enter)
  (w/wait-for-not-visible picker)
  (assert/assert-have-count "[data-cmdk-tag-picker-exit]" 0)
  (k/enter)
  (w/wait-for add-button))

(defn- extend!
  [parent first-property]
  (w/click (str dialog " .property-value:has-text('Root Tag')"))
  (util/press-seq parent {:delay 20})
  (w/click (str "[data-radix-popper-content-wrapper] .menu-link:has-text('" parent "')"))
  (k/esc)
  (w/wait-for-not-visible "[data-radix-popper-content-wrapper]")
  (w/wait-for (str dialog " .property-pair:has-text('" first-property "')")))

(def ^:private record-frames-js
  "Records, every animation frame, where the dialog's title, its property
  rows, the Add property row and the popups opened from it are."
  "() => {
     const rect = el => { if (!el) return null; const b = el.getBoundingClientRect(); return {l: b.left, t: b.top, r: b.right, b: b.bottom}; };
     // To be seen: not faded out, nor where Radix holds a popup before it
     // has placed it (above the window).
     const shown = el => {
       if (!el || parseFloat(getComputedStyle(el).opacity) < 0.1) return false;
       const b = el.getBoundingClientRect();
       return b.bottom > 0 && b.top < window.innerHeight;
     };
     const snap = () => {
       const d = document.querySelector(\"div[role='dialog'].ls-dialog-cmdk\");
       if (!d) return null;
       const content = [...document.querySelectorAll('[data-radix-popper-content-wrapper] > .ui__dropdown-menu-content')]
         .find(e => e.querySelector('.ls-property-dialog'));
       const row = d.querySelector('.ls-new-property');
       const label = row && row.querySelector('.ls-new-property-label');
       return {
         body: rect(d.querySelector('[data-popup-boundary]')),
         title: rect(d.querySelector('.ls-page-title .is-page-title-row')),
         rows: [...d.querySelectorAll('.property-pair')].map(e => ({name: e.innerText.split('\\n')[0].trim(), ...rect(e)})),
         add: rect(row),
         morph: row && row.getAttribute('data-morph'),
         label: shown(label),
         popup: shown(content) ? rect(content) : null,
         toolbar: shown(content) ? rect(content.querySelector('.ls-property-add.is-toolbar')) : null,
         lists: [...document.querySelectorAll('.ls-property-type-options, .ls-property-tag-filter')].filter(shown).map(rect)
       };
     };
     window.__apFrames = [];
     window.__apStop = false;
     const loop = () => {
       const s = snap();
       if (s) window.__apFrames.push(s);
       if (!window.__apStop && window.__apFrames.length < 3000) requestAnimationFrame(loop);
     };
     requestAnimationFrame(loop);
   }")

(def ^:private frame-violations-js
  "What any recorded frame showed out of place, and in how many frames."
  "() => {
     window.__apStop = true;
     const hit = (a, b) => !!a && !!b && Math.min(a.r, b.r) - Math.max(a.l, b.l) > 1 && Math.min(a.b, b.b) - Math.max(a.t, b.t) > 1;
     const out = {};
     const note = s => { out[s] = (out[s] || 0) + 1; };
     for (const f of window.__apFrames) {
       if (f.popup) {
         if (hit(f.popup, f.title)) note('the Add property popup covers the dialog title');
         for (const r of f.rows) if (hit(f.popup, r)) note('the Add property popup covers the row ' + r.name);
         if (f.popup.t < f.body.t - 1 || f.popup.b > f.body.b + 1) note('the Add property popup leaves the visible dialog body');
       }
       for (const r of f.rows) if (hit(f.toolbar, r)) note('the type bar covers the row ' + r.name);
       for (const l of f.lists) {
         if (hit(l, f.title)) note('a list opened from the type bar covers the dialog title');
         for (const r of f.rows) if (hit(l, r)) note('a list opened from the type bar covers the row ' + r.name);
       }
     }
     return out;
   }")

(defn- assert-no-frame-out-of-place
  [what]
  (let [violations (w/eval-js frame-violations-js)]
    (is (empty? violations) (str what ": " (pr-str violations)))))

(defn- frames
  []
  (w/eval-js "() => window.__apFrames"))

(defn- open-add-property!
  "Clicks + Add property and checks the combobox has the focus."
  []
  (w/click add-button)
  (w/wait-for combobox-input)
  (util/wait-timeout 400)
  (is (true? (w/eval-js (str "() => document.activeElement === document.querySelector('" combobox-input "')")))
      "focus lands in the Add property search input"))

(defn- choose-new-property-name!
  "Types `property` and picks its New option: the property's toolbar."
  [property]
  (util/press-seq property {:delay 20})
  (w/click (str popup " .menu-link:has-text('New option')"))
  (w/wait-for type-bar)
  (util/wait-timeout 300))

(defn- assert-toolbar-on-its-row
  "Before its type is chosen, the new property has its row: the Add property
  row turned into its band, the toolbar laid on it, clear of the row above."
  [property]
  (let [{:strs [add morph toolbar rows]} (last (frames))
        previous (last rows)]
    (is (= "covered" morph) (str property ": the Add property row is the new property's band"))
    (is (and toolbar
             (>= (- (min (get toolbar "b") (get add "b")) (max (get toolbar "t") (get add "t")))
                 (* 0.75 (- (get add "b") (get add "t")))))
        (str property ": the type bar lies on the band, " (pr-str {:toolbar toolbar :band add})))
    (is (<= (get previous "b") (inc (get toolbar "t")))
        (str property ": the type bar is clear of the row above, " (pr-str {:toolbar toolbar :previous previous})))))

(defn- assert-landed-in-place
  "The property lands where its toolbar was, and + Add property shows only
  at one place from the toolbar on: it never jumps in view."
  [property]
  (w/wait-for (str dialog " .property-pair:has-text('" property "')"))
  (w/wait-for-not-visible ".ls-add-property-morph-ghost")
  (util/wait-timeout 500)
  (let [fs (frames)
        toolbar-top (some #(get-in % ["toolbar" "t"]) (reverse fs))
        from-toolbar (drop-while #(nil? (get % "toolbar")) fs)
        row (some (fn [f] (some #(when (string/starts-with? (get % "name") property) %) (get f "rows"))) fs)
        ;; From one frame to the next, the row moved while its label showed
        jumps (->> (partition 2 1 from-toolbar)
                   (filter (fn [[a b]]
                             (and (get a "label") (get b "label")
                                  (> (Math/abs (double (- (get-in a ["add" "t"]) (get-in b ["add" "t"])))) 1))))
                   (map (fn [[a b]] [(get-in a ["add" "t"]) (get-in b ["add" "t"])])))]
    (is (some? toolbar-top) (str property ": its type bar showed"))
    ;; Within half a row: the band stands 8px below the list (`mt-2`).
    (is (and row toolbar-top (< (Math/abs (double (- (get row "t") toolbar-top))) 14))
        (str property ": it lands where its type bar was, " (pr-str {:row row :toolbar-top toolbar-top})))
    (is (empty? jumps)
        (str property ": + Add property never jumps in view once its type bar is up, " (pr-str jumps)))))

(defn- add-date-property!
  [property]
  (w/eval-js record-frames-js)
  (open-add-property!)
  (choose-new-property-name! property)
  (assert-toolbar-on-its-row property)
  (w/click ".ls-property-type-options .ls-property-type-option-name:text-is('Date')")
  (assert-landed-in-place property)
  (assert-no-frame-out-of-place property))

(defn- add-node-property!
  [property tag]
  (w/eval-js record-frames-js)
  (open-add-property!)
  (choose-new-property-name! property)
  (assert-toolbar-on-its-row property)
  (w/click ".ls-property-type-options .ls-property-type-option-name:text-is('Node')")
  (w/wait-for ".ls-property-tag-filter")
  (util/press-seq tag {:delay 20})
  (w/click (str ".ls-property-tag-filter .menu-link:has-text('" tag "')"))
  (assert-landed-in-place property)
  (assert-no-frame-out-of-place property))

(defn- repro!
  "The tag dialog for `Intern<sfx>`, extending `Person<sfx>` (Company, Role,
  Email), then Start date (Date) and Mentor (Node, tagged Person)."
  [sfx]
  (let [person (str "Person" sfx)
        company (str "Company" sfx)]
    (create-tag-with-properties! person [company (str "Role" sfx) (str "Email" sfx)])
    (open-new-tag-dialog! (str "Intern" sfx))
    (extend! person company)
    (add-date-property! (str "Start date " sfx))
    (add-node-property! (str "Mentor " sfx) person)
    (k/esc)
    (w/wait-for-not-visible dialog)))

(deftest add-property-in-the-tag-dialog-at-1440x900
  (testing "Add property opens below its row, its toolbar on the row it adds"
    (with-viewport 1440 900 #(repro! "Lp"))))

(deftest add-property-falls-back-with-its-band-at-1596x918
  (testing "the first Add property opens the ordinary way, below the row, and its toolbar still takes the row"
    (with-viewport
      1596 918
      (fn []
        (let [sfx "Fb"
              person (str "Person" sfx)
              company (str "Company" sfx)]
          (create-tag-with-properties! person [company (str "Role" sfx) (str "Email" sfx)])
          (open-new-tag-dialog! (str "Intern" sfx))
          (extend! person company)
          (w/click add-button)
          (w/wait-for combobox-input)
          (util/wait-timeout 400)
          (let [{:strs [fallback below]}
                (w/eval-js (str "() => {
                                   const p = document.querySelector(\"" popup "\");
                                   const row = document.querySelector(\"" add-button "\");
                                   return {fallback: !p.classList.contains('ls-add-property-morph'),
                                           below: p.getBoundingClientRect().top >= row.getBoundingClientRect().bottom};
                                 }"))]
            (is fallback "the combobox opened the ordinary way")
            (is below "below the row"))
          (k/esc)
          (w/wait-for-not-visible combobox-input)
          (add-date-property! (str "Start date " sfx))
          (add-node-property! (str "Mentor " sfx) person)
          (k/esc)
          (w/wait-for-not-visible dialog))))))

(deftest add-property-keeps-its-keyboard-in-the-tag-dialog-at-1440x900
  (testing "focus in the search input, ↓ moves the choice in view, Esc closes only the combobox and returns focus to the row"
    (with-viewport
      1440 900
      (fn []
        (let [sfx "Kb"
              person (str "Person" sfx)
              company (str "Company" sfx)]
          (create-tag-with-properties! person [company (str "Role" sfx) (str "Email" sfx)])
          (open-new-tag-dialog! (str "Intern" sfx))
          (extend! person company)
          (open-add-property!)
          (is (= "true" (w/eval-js (str "() => document.querySelector(\"" add-button "\").getAttribute('aria-expanded')")))
              "the row says its combobox is expanded")
          (let [chosen #(w/eval-js (str "() => document.querySelector(\"" popup " .menu-link.chosen\")?.innerText.trim()"))
                first-chosen (chosen)]
            (dotimes [_ 12] (k/arrow-down))
            (is (not= first-chosen (chosen)) "↓ moves the choice")
            (is (true? (w/eval-js (str "() => {
                                          const item = document.querySelector(\"" popup " .menu-link.chosen\");
                                          const list = item.closest('.item-results-wrap');
                                          const a = item.getBoundingClientRect(), b = list.getBoundingClientRect();
                                          return a.top >= b.top - 1 && a.bottom <= b.bottom + 1;
                                        }")))
                "the chosen row is scrolled into view")
            (is (true? (w/eval-js (str "() => document.activeElement === document.querySelector('" combobox-input "')")))
                "the focus stays in the search input"))
          (k/esc)
          (w/wait-for-not-visible combobox-input)
          (util/wait-timeout 300)
          (assert/assert-is-visible dialog)
          (is (true? (w/eval-js (str "() => document.activeElement === document.querySelector(\"" add-button "\")")))
              "Esc returns the focus to + Add property")
          (is (= "false" (w/eval-js (str "() => document.querySelector(\"" add-button "\").getAttribute('aria-expanded')"))))
          (k/esc)
          (w/wait-for-not-visible dialog))))))
