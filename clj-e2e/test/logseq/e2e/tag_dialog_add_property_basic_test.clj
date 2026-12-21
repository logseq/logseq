(ns logseq.e2e.tag-dialog-add-property-basic-test
  "Add property in the tag dialog the Omnibox turns into for a new tag, on
  laptop-size windows: its combobox opens below the row, never over the
  dialog's title or rows and within the dialog's body, which scrolls just
  far enough for it (eased, at once with reduced motion) and stays there; a
  new property's toolbar sits on a row of its own, the row it adds (its
  band), from the first frame it shows; its still copy takes over from it in
  the same place, never alongside it; and the property lands where the
  toolbar was. In a body too short for a list, the list is sized to the
  room left instead."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest testing is use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import (com.microsoft.playwright Page$EmulateMediaOptions)
           (com.microsoft.playwright.options ReducedMotion)))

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

(defn- with-reduced-motion
  [f]
  (let [page (w/get-page)
        emulate! #(.emulateMedia page (doto (Page$EmulateMediaOptions.) (.setReducedMotion %)))]
    (emulate! ReducedMotion/REDUCE)
    (try
      (f)
      (finally
        (emulate! ReducedMotion/NO_PREFERENCE)))))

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
  rows, the Add property row and the popups opened from it are, how far the
  dialog body is scrolled, and the toolbar's still copy."
  "() => {
     const rect = el => { if (!el) return null; const b = el.getBoundingClientRect(); return {l: b.left, t: b.top, r: b.right, b: b.bottom}; };
     // Painted at all: no faded-out ancestor, not hidden.
     const painted = el => {
       for (let n = el; n && n !== document; n = n.parentElement) {
         const cs = getComputedStyle(n);
         if (cs.visibility === 'hidden' || cs.display === 'none' || parseFloat(cs.opacity) === 0) return false;
       }
       return !!el;
     };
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
       const body = d.querySelector('[data-popup-boundary]');
       const ghost = document.querySelector('.ls-add-property-morph-ghost');
       return {
         ts: performance.now(),
         scroll: body.scrollTop,
         live: content && painted(content) && content.getBoundingClientRect().bottom > 0 ? rect(content) : null,
         ghost: ghost && painted(ghost) ? rect(ghost) : null,
         body: rect(body),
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
     let lastLive = null, copyChecked = false;
     for (const f of window.__apFrames) {
       if (f.live && f.ghost) note('the type bar and its still copy both show');
       if (f.ghost && lastLive && !copyChecked) {
         copyChecked = true;
         const off = Math.max(...['l', 't', 'r', 'b'].map(k => Math.abs(f.ghost[k] - lastLive[k])));
         if (off > 0.5) note('the still copy is ' + off.toFixed(1) + 'px off the type bar');
       }
       if (f.live) lastLive = f.live;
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

(def ^:private room-js
  "Where the dialog body, its scroll, the Add property row and the combobox
  are, and how much of its results list shows."
  (str "() => {
          const d = document.querySelector(\"" dialog "\");
          const body = d.querySelector('[data-popup-boundary]');
          const p = document.querySelector(\"" popup "\");
          const wrap = p && p.querySelector('.item-results-wrap');
          const rect = el => { const b = el.getBoundingClientRect(); return {t: b.top, b: b.bottom}; };
          return {scroll: body.scrollTop, body: rect(body), row: rect(d.querySelector('.ls-new-property')),
                  popup: p && rect(p), morph: !!p && p.classList.contains('ls-add-property-morph'),
                  shown: wrap && wrap.clientHeight, results: wrap && wrap.scrollHeight};
        }"))

(defn- room [] (w/eval-js room-js))

(defn- open-add-property!
  "Clicks + Add property and checks the combobox has the focus. Returns
  where things were before the click and once the body has made room."
  []
  (let [before (room)]
    (w/click add-button)
    (w/wait-for combobox-input)
    (util/wait-timeout 700)
    (is (true? (w/eval-js (str "() => document.activeElement === document.querySelector('" combobox-input "')")))
        "focus lands in the Add property search input")
    {:before before :after (room)}))

(def ^:private shui-reserve
  "Kept free under a dropdown in a dialog body: shui's collision padding
  (8px) and the 10px shui.css keeps under it."
  18)

(defn- assert-scrolled-just-enough
  "The body scrolled no more than to have the combobox's whole list fit
  (`block: \"nearest\"`): its bottom ends at the body's padding when it
  scrolled, and the row stays in view. `whole?` false where the body is too
  short for it: there the list is sized to the room left."
  [what {:keys [before after]} whole?]
  (let [{:strs [scroll body row shown results morph] list-box "popup"} after
        delta (- scroll (get before "scroll"))
        limit (- (get body "b") shui-reserve)]
    (is morph (str what ": the combobox opens over the row"))
    (is (>= delta 0) (str what ": the body never scrolls back"))
    (is (>= (get row "t") (- (get body "t") 0.5)) (str what ": the row stays in view, " (pr-str {:row row :body body})))
    (is (<= (get list-box "b") (+ limit 1)) (str what ": the list ends inside the body, " (pr-str {:list list-box :limit limit})))
    (when (> delta 0.5)
      (is (>= (get list-box "b") (- limit 1.5))
          (str what ": scrolled " delta "px, just far enough: the list ends at the body's padding, " (pr-str {:list list-box :limit limit}))))
    (when whole?
      (is (>= shown (- (min 246 results) 1))
          (str what ": its whole list shows, " (pr-str {:shown shown :results results}))))
    delta))

(defn- assert-eased-scroll
  "The scroll that made room took about 150-200ms over several frames, or a
  single frame with reduced motion."
  [what instant?]
  (let [scrolls (map #(get % "scroll") (frames))
        start (first scrolls)
        end (last scrolls)
        fs (frames)
        moved (keep-indexed (fn [i [a b]] (when (not= (get a "scroll") (get b "scroll")) (inc i)))
                            (partition 2 1 fs))
        steps (count (distinct (remove (hash-set start end) scrolls)))]
    (when (> (- end start) 4)
      (if instant?
        (is (zero? steps) (str what ": with reduced motion the body is there at once, " (pr-str (distinct scrolls))))
        (let [ms (- (get (nth fs (last moved)) "ts") (get (nth fs (dec (first moved))) "ts"))]
          (is (>= steps 2) (str what ": the body eases there over frames, " (pr-str (distinct scrolls))))
          (is (<= 100 ms 330) (str what ": in about 150-200ms, took " (Math/round (double ms)) "ms")))))))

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

(defn- assert-stayed
  "Once the property has landed the body is where the combobox took it:
  never scrolled back, the rows above where they were."
  [property opened]
  (let [{:strs [scroll]} (room)
        fs (frames)
        backs (->> (partition 2 1 fs)
                   (filter (fn [[a b]] (< (get b "scroll") (- (get a "scroll") 0.5))))
                   (map (fn [[a b]] [(get a "scroll") (get b "scroll")])))
        first-row #(-> % (get "rows") first (get "t"))]
    (is (empty? backs) (str property ": the body never scrolls back, " (pr-str backs)))
    (is (>= scroll (- (get-in opened [:after "scroll"]) 0.5))
        (str property ": it stays scrolled where the combobox took it, " (pr-str {:opened (get-in opened [:after "scroll"]) :now scroll})))
    (is (< (Math/abs (double (- (first-row (last fs)) (first-row (first (drop-while #(nil? (get % "toolbar")) fs)))))) 1)
        (str property ": the rows above stay where they were"))))

(defn- add-date-property!
  ([property] (add-date-property! property {}))
  ([property {:keys [whole? instant? check-room?] :or {whole? true check-room? true}}]
   (w/eval-js record-frames-js)
   (let [opened (open-add-property!)]
     (when check-room?
       (assert-scrolled-just-enough property opened whole?)
       (assert-eased-scroll property instant?))
     (choose-new-property-name! property)
     (assert-toolbar-on-its-row property)
     (w/click ".ls-property-type-options .ls-property-type-option-name:text-is('Date')")
     (assert-landed-in-place property)
     (assert-stayed property opened)
     (assert-no-frame-out-of-place property)
     opened)))

(defn- add-node-property!
  ([property tag] (add-node-property! property tag {}))
  ([property tag {:keys [whole? instant? check-room?] :or {whole? true check-room? true}}]
   (w/eval-js record-frames-js)
   (let [opened (open-add-property!)]
     (when check-room?
       (assert-scrolled-just-enough property opened whole?)
       (assert-eased-scroll property instant?))
     (choose-new-property-name! property)
     (assert-toolbar-on-its-row property)
     (w/click ".ls-property-type-options .ls-property-type-option-name:text-is('Node')")
     (w/wait-for ".ls-property-tag-filter")
     (util/press-seq tag {:delay 20})
     (w/click (str ".ls-property-tag-filter .menu-link:has-text('" tag "')"))
     (assert-landed-in-place property)
     (assert-stayed property opened)
     (assert-no-frame-out-of-place property)
     opened)))

(defn- setup!
  "The tag dialog for `Intern<sfx>`, extending `Person<sfx>` (Company, Role,
  Email)."
  [sfx]
  (let [person (str "Person" sfx)
        company (str "Company" sfx)]
    (create-tag-with-properties! person [company (str "Role" sfx) (str "Email" sfx)])
    (open-new-tag-dialog! (str "Intern" sfx))
    (extend! person company)
    person))

(defn- repro!
  "The tag dialog for `Intern<sfx>`, extending `Person<sfx>` (Company, Role,
  Email), then Start date (Date) and Mentor (Node, tagged Person). Returns
  how far the body scrolled for each."
  ([sfx] (repro! sfx {}))
  ([sfx opts]
   (let [person (setup! sfx)
         a (add-date-property! (str "Start date " sfx) opts)
         b (add-node-property! (str "Mentor " sfx) person opts)]
     (k/esc)
     (w/wait-for-not-visible dialog)
     (mapv (fn [{:keys [before after]}] (- (get after "scroll") (get before "scroll"))) [a b]))))

(deftest add-property-in-the-tag-dialog-at-1440x900
  (testing "Add property opens below its row, the body scrolling just enough for it, its toolbar on the row it adds"
    (with-viewport 1440 900 #(repro! "Lp"))))

(deftest add-property-at-once-with-reduced-motion-at-1280x800
  (testing "with reduced motion the body makes room in one frame"
    (with-reduced-motion
      #(with-viewport 1280 800 (fn [] (repro! "Rm" {:instant? true}))))))

(deftest add-property-unchanged-at-1596x1200
  (testing "with room enough, the body doesn't scroll"
    (with-viewport
      1596 1200
      #(is (= [0 0] (mapv (fn [d] (Math/round (double d))) (repro! "Lg")))
           "no scroll for either property"))))

(deftest add-property-lists-shrink-in-a-short-dialog-at-1280x440
  (testing "where the body can't scroll far enough, the lists are sized to the room left, below their rows"
    (with-viewport
      1280 440
      (fn []
        (let [sfx "Sh"
              _person (setup! sfx)
              property (str "Start date " sfx)]
          (w/eval-js record-frames-js)
          (let [opened (open-add-property!)
                {:strs [row body]} (:after opened)]
            (assert-scrolled-just-enough property opened false)
            (is (< (- (get row "t") (get body "t")) 9)
                (str property ": it scrolled as far as it can, the row at the top, " (pr-str {:row row :body body})))
            (choose-new-property-name! property)
            (assert-toolbar-on-its-row property)
            (let [{:strs [side top bottom bar-bottom body-bottom whole rows]}
                  (w/eval-js (str "() => {
                                     const l = document.querySelector('.ls-property-type-options');
                                     const bar = document.querySelector(\"" type-bar "\");
                                     const body = document.querySelector(\"" dialog " [data-popup-boundary]\");
                                     const b = l.getBoundingClientRect();
                                     const rows = [...l.querySelectorAll('[role=option]')].filter(o => { const r = o.getBoundingClientRect(); return r.top >= b.top - 1 && r.bottom <= b.bottom + 1; }).length;
                                     return {side: l.getAttribute('data-side'), top: b.top, bottom: b.bottom,
                                             'bar-bottom': bar.getBoundingClientRect().bottom, 'body-bottom': body.getBoundingClientRect().bottom,
                                             whole: l.querySelectorAll('[role=option]').length, rows};
                                   }"))]
              (is (= "bottom" side) "the type list opens below its bar, not flipped")
              (is (>= top (- bar-bottom 1)) (str "below the bar, " (pr-str {:top top :bar-bottom bar-bottom})))
              (is (<= bottom (- body-bottom 7)) (str "inside the body, " (pr-str {:bottom bottom :body-bottom body-bottom})))
              (is (< 0 rows 5) (str "sized to the room left: fewer than 5 of its " whole " types show, " rows " do")))
            (w/click ".ls-property-type-options .ls-property-type-option-name:text-is('Date')")
            (assert-landed-in-place property)
            (assert-stayed property opened)
            (assert-no-frame-out-of-place property))
          (k/esc)
          (w/wait-for-not-visible dialog))))))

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
          ;; The ordinary combobox doesn't scroll the body.
          (add-date-property! (str "Start date " sfx) {:check-room? false})
          (let [{:keys [before after]} (add-node-property! (str "Mentor " sfx) person)]
            (is (pos? (- (get after "scroll") (get before "scroll")))
                "the second Add property scrolls the body to fit"))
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
          (let [scroll (get (room) "scroll")]
            (k/esc)
            (w/wait-for-not-visible combobox-input)
            (util/wait-timeout 300)
            (is (= scroll (get (room) "scroll")) "Esc leaves the body where it was"))
          (assert/assert-is-visible dialog)
          (is (true? (w/eval-js (str "() => document.activeElement === document.querySelector(\"" add-button "\")")))
              "Esc returns the focus to + Add property")
          (is (= "false" (w/eval-js (str "() => document.querySelector(\"" add-button "\").getAttribute('aria-expanded')"))))
          (k/esc)
          (w/wait-for-not-visible dialog))))))
