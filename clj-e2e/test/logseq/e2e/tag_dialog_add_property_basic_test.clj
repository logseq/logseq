(ns logseq.e2e.tag-dialog-add-property-basic-test
  "Add property in the tag dialog the Omnibox turns into for a new tag, on
  laptop-size windows: its combobox opens below the row, never over the
  dialog's title or rows and within the dialog's body. The body scrolls just
  far enough to show its whole list (eased, at once with reduced motion),
  but no further than keeps the letters of the dialog's heading in view;
  there the list is sized to the room left, down to 5 rows, and only for 5
  rows does it scroll past the heading. The type list and the tag chooser
  after it are sized to the room left, the body scrolling for their first 5
  rows alone: by the same px whichever frame of its zoom-in a list is
  measured in, and not as a list is scrolled. It never scrolls back, and the
  popups opened from the row move with it in every frame it scrolls in. A new
  property's toolbar sits on a row of its own, the row it adds (its band),
  from the first frame it shows; its still copy takes over from it in the
  same place, never alongside it; and the property lands where the toolbar
  was. Closed while the property is still being created, the toolbar leaves
  it to join the tag once it is."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest testing is use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.settings :as settings]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import (com.microsoft.playwright Page$EmulateMediaOptions)
           (com.microsoft.playwright.options ReducedMotion)
           (java.nio.file Files NoSuchFileException)))

(def ^:private under-load?
  "Whether the suite runs on a machine kept busy on purpose (a load run sets
  LOGSEQ_E2E_UNDER_LOAD=1). Only then may an ease the browser painted too few
  frames of to show its steps go unchecked; never inferred from timing."
  (= "1" (System/getenv "LOGSEQ_E2E_UNDER_LOAD")))

(def ^:private *ease-skips
  "How many eases, too few frames of which were painted under load, went
  without their check of steps, and of their floor: for the summary."
  (atom {:steps 0 :floor 0}))

(def ^:private contended-steal-pct
  "Host CPU steal (the share of CPU time the hypervisor gave other machines,
  as on a shared CI runner) above which, around an ease, too few frames
  painted of it, or a floor its frames leave open, are a contended-host skip
  (`assert-eased-scroll`)."
  5)

(def ^:private steal-sample-ms
  "The least time host CPU steal is read over: /proc/stat counts 100 ticks
  a second a CPU, so 1s counts 200 or more on a CI runner's 2 CPUs or more,
  0.5% a tick at most."
  1000)

(def ^:private suite-steal-sample-ms
  "How long the host CPU steal is read over at the start of the suite."
  1500)

(def ^:private steal-stub
  "Test-only, refused in CI: LOGSEQ_E2E_STEAL_STUB=<percent> stands in for
  every reading of host CPU steal, to prove the contended-host skip without
  a contended host."
  (when-let [s (not-empty (System/getenv "LOGSEQ_E2E_STEAL_STUB"))]
    (or (parse-double s)
        (throw (ex-info "LOGSEQ_E2E_STEAL_STUB is a percent, as 10" {:LOGSEQ_E2E_STEAL_STUB s})))))

(def ^:private *contended-skips
  "How many eases, read with host CPU steal above `contended-steal-pct`
  around them, went without their check of steps, and of their floor, and
  the most steal read, all CPUs' and any one CPU's (nil: no /proc/stat, not
  Linux): for the summary."
  (atom {:steps 0 :floor 0 :steal-max nil :cpu-steal-max nil}))

(def ^:private proc-stat
  "Where Linux keeps the CPUs' times since boot."
  "/proc/stat")

(defn- line-ticks
  "A cpu line of `proc-stat`'s times, in ticks: the hypervisor's steal, and
  the total (user, nice, system, idle, iowait, irq, softirq, steal: guest
  time is in user and nice already); nil where it has fewer than 8."
  [fields]
  (let [ticks (mapv parse-long (take 8 fields))]
    (when (and (= 8 (count ticks)) (every? some? ticks))
      {:steal (peek ticks) :total (reduce + ticks)})))

(defn- cpu-ticks
  "`proc-stat`'s CPU times since boot, in ticks (`line-ticks`): its first
  line's, all CPUs', as `:steal` and `:total`, and under `:cpus` each CPU's
  own (its cpuN line), by name. nil where there is none (not Linux): then no
  ease is a contended-host skip. Read through NIO: a FileInputStream's
  `available` can fail on procfs."
  []
  (when-let [lines (try (with-open [r (Files/newBufferedReader (.toPath (java.io.File. ^String proc-stat)))]
                          (doall (take-while #(string/starts-with? % "cpu") (line-seq r))))
                        (catch NoSuchFileException _ nil))]
    (let [[label & fields] (some-> (first lines) string/trim (string/split #"\s+"))
          all (line-ticks fields)]
      (when-not (and (= "cpu" label) all)
        (throw (ex-info (str proc-stat "'s first line is not the cpu line with its 8 times, steal the 8th")
                        {:line (first lines)})))
      (assoc all :cpus (into {}
                             (keep (fn [line]
                                     (let [[label & fields] (string/split (string/trim line) #"\s+")]
                                       (when-let [ticks (and (re-matches #"cpu\d+" label) (line-ticks fields))]
                                         [label ticks]))))
                             (rest lines))))))

(defn- steal-pct
  "The share of the ticks from `a` to `b` (`line-ticks`) that was steal, in
  percent; nil where none passed."
  [a b]
  (let [total (- (:total b) (:total a))]
    (when (pos? total)
      (* 100.0 (/ (- (:steal b) (:steal a)) total)))))

(defn- steal-during
  "Does `(f)` and returns `[ret steal]`: `ret` is what it returned, `steal`
  the host CPU steal over the time it took, waited out to `steal-sample-ms`
  where shorter, as `{:pct :ms :cpu-pct :cpu}`. `:pct`, all CPUs', is what
  is checked against `contended-steal-pct`: LOGSEQ_E2E_STEAL_STUB's where it
  is set, else nil where there is no /proc/stat (not Linux). `:cpu-pct` is
  logged only: the most steal any one CPU had over the same time (the cpuN
  lines; `:cpu` names it), read from /proc/stat even where the stub stands
  in for `:pct`, nil where there is none. The summary keeps the most of
  each."
  [f]
  (let [t0 (System/nanoTime)
        ms #(/ (- (System/nanoTime) t0) 1e6)
        a (cpu-ticks)
        ret (f)]
    (when (and (or a steal-stub) (< (ms) steal-sample-ms))
      (Thread/sleep (long (Math/ceil (- steal-sample-ms (ms))))))
    (let [b (cpu-ticks)
          pct (or steal-stub (when (and a b) (steal-pct a b)))
          [cpu cpu-pct] (when (and a b)
                          (->> (:cpus b)
                               (keep (fn [[cpu ticks]]
                                       (when-let [pct (some-> (get-in a [:cpus cpu]) (steal-pct ticks))]
                                         [cpu pct])))
                               (sort-by second)
                               last))]
      (when pct
        (swap! *contended-skips update :steal-max (fnil max pct) pct))
      (when cpu-pct
        (swap! *contended-skips update :cpu-steal-max (fnil max cpu-pct) cpu-pct))
      [ret {:pct pct :ms (ms) :cpu-pct cpu-pct :cpu cpu}])))

(defn- contended?
  "Whether the host CPU steal `steal` (`steal-during`'s) is above
  `contended-steal-pct`."
  [{:keys [pct]}]
  (boolean (and pct (> pct contended-steal-pct))))

(defn- cpu-steal-str
  "The most steal one CPU had (`steal-during`'s `:cpu-pct`), logged only."
  [{:keys [cpu-pct cpu]}]
  (if cpu-pct
    (str "per-CPU max " (format "%.2f" (double cpu-pct)) "%" (when cpu (str ", " cpu)))
    "per-CPU steal unreadable"))

(defn- steal-str
  [{:keys [pct ms] :as steal}]
  (str "host CPU steal " (format "%.2f" (double pct)) "% over " (format "%.1f" (/ ms 1000)) "s"
       (when steal-stub " (stubbed, LOGSEQ_E2E_STEAL_STUB)")
       " (" (cpu-steal-str steal) ")"))

(defn- ci?
  []
  (not (contains? #{nil "" "0" "false"} (some-> (System/getenv "CI") string/lower-case))))

(defn- report-ease-skips
  "Counts the eases left unchecked, under load and on a contended host, and
  prints them after the suite. First, in CI, refuses LOGSEQ_E2E_UNDER_LOAD:
  the floor's guarantee that it rejects a too-short ease is proven only
  without it (at idle), so CI must run the floor without it
  (`assert-eased-scroll`); and LOGSEQ_E2E_STEAL_STUB, which would let any
  starved ease off as contended. Then reads the host CPU steal over
  `suite-steal-sample-ms`. Each ease reads it again, over the time around
  it (`steal-during`), as its trigger and its frames are taken: a spike
  midway through the suite is caught by the eases it starves, and lets off
  no other. On a contended host (above `contended-steal-pct` around an
  ease), its too few frames, or a floor they leave open, are a counted,
  logged contended-host skip, never a pass; a too-short ease and one with
  no trigger seen fail all the same. Where there is no /proc/stat (not
  Linux) there are none. Each reading also logs the most steal any one CPU
  had over the same time (its cpuN line), in the skips, the failures and
  the summary: for the record only, the rule stays on all CPUs' steal."
  [f]
  (when (and (ci?) (not (string/blank? (System/getenv "LOGSEQ_E2E_UNDER_LOAD"))))
    (throw (ex-info (str "LOGSEQ_E2E_UNDER_LOAD is set while CI is: CI must run the Add property"
                         " ease floor without it, where its rejection of a too-short ease is proven."
                         " Unset LOGSEQ_E2E_UNDER_LOAD (it is for deliberately loaded local runs).")
                    {:ci (System/getenv "CI") :LOGSEQ_E2E_UNDER_LOAD (System/getenv "LOGSEQ_E2E_UNDER_LOAD")})))
  (when (and (ci?) (not (string/blank? (System/getenv "LOGSEQ_E2E_STEAL_STUB"))))
    (throw (ex-info (str "LOGSEQ_E2E_STEAL_STUB is set while CI is: CI must read the host CPU steal"
                         " it runs on. Unset LOGSEQ_E2E_STEAL_STUB (it is for proving the contended-host"
                         " skip locally).")
                    {:ci (System/getenv "CI") :LOGSEQ_E2E_STEAL_STUB (System/getenv "LOGSEQ_E2E_STEAL_STUB")})))
  (reset! *ease-skips {:steps 0 :floor 0})
  (reset! *contended-skips {:steps 0 :floor 0 :steal-max nil :cpu-steal-max nil})
  (let [[_ steal] (steal-during #(Thread/sleep (long suite-steal-sample-ms)))]
    (println (if (:pct steal)
               (str "Add property eases: " (steal-str steal) " at the start of the suite; above "
                    contended-steal-pct "% around an ease, its too few frames or open floor are a contended-host skip")
               (str "Add property eases: no " proc-stat " (not Linux), host CPU steal can't be read: no contended-host skips"))))
  (try
    (f)
    (finally
      (let [{:keys [steps floor]} @*ease-skips]
        (println (str "Eases unchecked, too few frames painted under load (LOGSEQ_E2E_UNDER_LOAD="
                      (if under-load? "1" "unset") "), skips: steps=" steps " floor=" floor
                      (when under-load? "; floor under load: informational; rejection proven at idle"))))
      (let [{:keys [steps floor steal-max cpu-steal-max]} @*contended-skips]
        (println (str "Eases unchecked on a contended host (CPU steal above " contended-steal-pct
                      "% around them; never a pass), contended-host skips: steps=" steps " floor=" floor
                      (if steal-max
                        (str " (steal max " (format "%.2f" (double steal-max)) "%"
                             (when steal-stub ", stubbed by LOGSEQ_E2E_STEAL_STUB")
                             " (" (cpu-steal-str {:cpu-pct cpu-steal-max}) "; logged only, the rule is on all CPUs'))")
                        (str " (steal unreadable: no " proc-stat ")"))))))))

(use-fixtures :once report-ease-skips fixtures/open-page)
(use-fixtures :each fixtures/new-logseq-page fixtures/validate-graph)

(def ^:private dialog "div[role='dialog'].ls-dialog-cmdk")
(def ^:private add-button (str dialog " .ls-new-property .jtrigger"))
(def ^:private picker "[data-cmdk-tag-picker]")
(def ^:private popup
  "The Add property combobox, and later the new property's toolbar."
  "[data-radix-popper-content-wrapper] > .ui__dropdown-menu-content:has(.ls-property-dialog)")
(def ^:private combobox-input (str popup " input.cp__select-input"))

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

(def ^:private record-painted-frames-js
  "Records each painted frame: how far the dialog body is scrolled, and how
  far each popup opened from + Add property (its combobox, then the toolbar;
  the type list; the tag chooser) is from that row. Sampled in a
  ResizeObserver callback, which runs after the frame's animation frame
  callbacks (and the microtasks they queue) and its layout, before paint: an
  element resized in every frame has it run in every frame."
  (str "() => {
          const probe = document.createElement('div');
          probe.style.cssText = 'position:fixed;left:-40px;top:0;width:1px;height:1px;pointer-events:none';
          document.body.appendChild(probe);
          const kinds = [['type list', '.ls-property-type-options'], ['tag chooser', '.ls-property-tag-filter'],
                         ['combobox or toolbar', '.ls-property-dialog']];
          window.__paintedFrames = [];
          window.__paintedStop = false;
          const sample = () => {
            const d = document.querySelector(\"" dialog "\");
            const body = d && d.querySelector('[data-popup-boundary]');
            const row = d && d.querySelector('.ls-new-property');
            if (!body || !row) return;
            const rowTop = row.getBoundingClientRect().top;
            const popups = {};
            for (const w of document.querySelectorAll('[data-radix-popper-content-wrapper]')) {
              const kind = kinds.find(([_, sel]) => w.querySelector(sel));
              const b = w.getBoundingClientRect();
              // Placed: Radix holds a popup above the window until then
              if (kind && b.bottom > 0) popups[kind[0]] = b.top - rowTop;
            }
            window.__paintedFrames.push({scroll: body.scrollTop, popups});
          };
          const observer = new ResizeObserver(sample);
          observer.observe(probe);
          let n = 0;
          const tick = () => {
            if (window.__paintedStop) { observer.disconnect(); probe.remove(); return; }
            probe.style.width = (++n % 2 + 1) + 'px';
            requestAnimationFrame(tick);
          };
          requestAnimationFrame(tick);
        }"))

(def ^:private painted-scrolls-js
  "Stops `record-painted-frames-js`. For each scroll of the dialog body (its
  painted frames, a few still ones apart at most): how far it went, in how
  many frames, and for each popup open in the frame before it, how far it
  was from where it was against the row then, in each frame the body
  scrolled in and the 2 after."
  "() => {
     window.__paintedStop = true;
     const fs = window.__paintedFrames;
     const runs = [];
     for (let i = 1; i < fs.length; i++) {
       if (Math.abs(fs[i].scroll - fs[i - 1].scroll) < 0.5) continue;
       const run = runs[runs.length - 1];
       if (run && i - run.end <= 3) run.end = i; else runs.push({start: i, end: i});
     }
     return runs.map(({start, end}) => {
       const before = fs[start - 1];
       const frames = fs.slice(start, Math.min(fs.length, end + 3));
       const off = {};
       for (const kind of Object.keys(before.popups)) {
         off[kind] = frames.map(f => f.popups[kind] == null ? null : +(f.popups[kind] - before.popups[kind]).toFixed(2));
       }
       return {scrolled: fs[end].scroll - before.scroll, frames: end - start + 1,
               scrolls: frames.map(f => f.scroll), off};
     });
   }")

(defn- assert-popups-move-with-the-row
  "Each popup opened from + Add property kept as far from the row as it was
  when the body began to scroll, within half a pixel, in every painted frame
  of the scroll: it moved with the row, in the same frame. `runs` are
  `painted-scrolls-js`'s."
  [what instant? runs]
  (let [with-popups (filter #(seq (get % "off")) runs)]
    (is (seq with-popups) (str what ": the body scrolled with a popup open, " (pr-str runs)))
    (doseq [{:strs [scrolled frames scrolls off]} with-popups
            [kind offs] off]
      (is (every? #(or (nil? %) (<= (Math/abs (double %)) 0.5)) offs)
          (str what ": the " kind " moved with its row as the body scrolled " scrolled "px in "
               frames " frames; px off the row in each frame: " (pr-str offs)
               ", the body's scrollTop: " (pr-str scrolls))))
    (when-not instant?
      (is (some #(>= (get % "frames") 2) with-popups)
          (str what ": the body eased over frames with a popup open, " (pr-str (map #(get % "frames") with-popups)))))))

(defn- assert-no-frame-out-of-place
  [what]
  (let [violations (w/eval-js frame-violations-js)]
    (is (empty? violations) (str what ": " (pr-str violations)))))

(defn- frames
  []
  (w/eval-js "() => window.__apFrames"))

(def ^:private flow-js
  "Where the dialog body is and how far it is scrolled; where the letters of
  its heading start (the top of the title's first line of text, and below it
  the room its font keeps above the tallest of them); where the Add property
  row is; and of the list open in the flow (the combobox's results, the type
  list, the tag chooser): where it is, how many of its rows show whole, how
  far the bottom of its scroll area is below its fifth row, and whether its
  whole list shows (the combobox's, up to its 246px)."
  (str "() => {
          const d = document.querySelector(\"" dialog "\");
          const body = d.querySelector('[data-popup-boundary]');
          const rect = el => { const b = el.getBoundingClientRect(); return {t: b.top, b: b.bottom}; };
          const title = d.querySelector('.ls-page-title .is-page-title-row .block-title-wrap');
          let ink = null;
          if (title) {
            const range = document.createRange();
            range.selectNodeContents(title);
            const line = range.getClientRects()[0];
            const ctx = document.createElement('canvas').getContext('2d');
            ctx.font = getComputedStyle(title).font;
            const m = ctx.measureText(title.textContent);
            ink = line.top + m.fontBoundingBoxAscent - m.actualBoundingBoxAscent;
          }
          const p = document.querySelector(\"" popup "\");
          const typeList = document.querySelector('.ls-property-type-options');
          const tagList = document.querySelector('.ls-property-tag-filter');
          const [kind, box, viewport, rowSel] =
            typeList ? ['type list', typeList, typeList.querySelector('[data-radix-select-viewport]'), '[role=option]']
            : tagList ? ['tag chooser', tagList, tagList.querySelector('.item-results-wrap'), '.menu-link']
            : p && p.querySelector('.item-results-wrap') ? ['combobox', p, p.querySelector('.item-results-wrap'), '.menu-link']
            : [null, null, null, null];
          let rows = null, fifthGap = null, whole = null;
          if (viewport) {
            const v = viewport.getBoundingClientRect();
            const all = [...viewport.querySelectorAll(rowSel)];
            rows = all.filter(r => { const b = r.getBoundingClientRect(); return b.top >= v.top - 0.5 && b.bottom <= v.bottom + 0.5; }).length;
            const fifth = all[Math.min(4, all.length - 1)];
            fifthGap = fifth ? v.bottom - fifth.getBoundingClientRect().bottom : null;
            whole = kind === 'combobox' ? viewport.clientHeight >= Math.min(246, viewport.scrollHeight) - 1
                                        : viewport.scrollHeight <= viewport.clientHeight + 1;
          }
          return {scroll: body.scrollTop, body: rect(body), ink, row: rect(d.querySelector('.ls-new-property')),
                  morph: !!p && p.classList.contains('ls-add-property-morph'),
                  kind, list: box && rect(box), rows, fifthGap, whole,
                  side: box && box.getAttribute('data-side'),
                  bar: p && p.querySelector('.ls-property-add.is-toolbar') && rect(p.querySelector('.ls-property-add.is-toolbar'))};
        }"))

(defn- flow [] (w/eval-js flow-js))

(def ^:private shui-reserve
  "Kept free under a dropdown in a dialog body: shui's collision padding
  (8px) and the 10px shui.css keeps under it."
  18)

(defn- heading-in?
  "Whether the letters of the dialog's heading are in view."
  [{:strs [ink body]}]
  (and ink (>= ink (- (get body "t") 0.5))))

(defn- at-top?
  "Whether the Add property row is as high as the body scrolls it: at the top."
  [{:strs [row body]}]
  (< (- (get row "t") (get body "t")) 9))

(defn- assert-room-rule
  "The body made room for the list now open in the flow by the rule: never
  back; for the combobox the least that shows its whole list, but no further
  than keeps the heading's letters in view, where it is sized to the room
  left down to 5 rows, and past the heading only as far as 5 rows take; for
  the lists after it, only as far as their first 5 rows take. The row stays
  in view, and the list below it within the body; where even that is short
  of 5 rows, the row is at the top. Returns how far it scrolled."
  [what before after]
  (let [{:strs [scroll body row kind list rows fifthGap whole side bar]} after
        delta (- scroll (get before "scroll"))
        scrolled? (> delta 0.5)
        just-5? (and fifthGap (< -0.5 fifthGap 1.5))
        state (pr-str {:delta delta :rows rows :fifth-gap fifthGap :whole whole :ink (get after "ink")
                       :body body :row row :list list})]
    (is (some? kind) (str what ": a list shows"))
    (is (>= delta -0.5) (str what ": the body never scrolls back, " state))
    (is (>= (get row "t") (- (get body "t") 0.5)) (str what ": the row stays in view, " state))
    (is (<= (get list "b") (+ (- (get body "b") (if (= kind "combobox") shui-reserve 8)) 1))
        (str what ": the " kind " fits inside the body, " state))
    (is (or (>= rows 5) whole (at-top? after))
        (str what ": the " kind " shows 5 rows or more (or all it has), or the row is as high as it goes, " state))
    (if (= kind "combobox")
      (do
        (is (get after "morph") (str what ": the combobox opens over the row"))
        (when scrolled?
          (is (>= (get list "b") (- (get body "b") shui-reserve 1.5))
              (str what ": it scrolled no further than for its list, which ends at the body's padding, " state)))
        (cond
          whole
          (when (heading-in? before)
            (is (heading-in? after) (str what ": its whole list fit with the heading in view, " state)))

          (heading-in? after)
          (when scrolled?
            (is (< (- (get after "ink") (get body "t")) 1.5)
                (str what ": short of its whole list, it scrolled up to the heading's letters, " state)))

          :else
          (when scrolled?
            (is (or just-5? (at-top? after))
                (str what ": past the heading only as far as 5 rows take, " state)))))
      (do
        (is (= "bottom" side) (str what ": the " kind " opens below its bar, not flipped"))
        (is (>= (get list "t") (- (get bar "b") 1)) (str what ": below the bar, " state))
        (if scrolled?
          (is (or just-5? (at-top? after))
              (str what ": the " kind " scrolled only as far as its first 5 rows take, " state))
          (is (or (>= rows 5) whole (at-top? after))
              (str what ": the " kind " had room for 5 rows, " state)))))
    delta))

(defn- bring-add-button-into-view!
  "Scrolls + Add property into view, as a click would first: in a short
  dialog it is below the body's fold."
  []
  (.scrollIntoViewIfNeeded (w/-query add-button))
  (util/wait-timeout 300))

(defn- open-add-property!
  "Clicks + Add property and checks the combobox has the focus. Returns
  where things were before the click and once the body has made room."
  []
  (bring-add-button-into-view!)
  (let [before (flow)]
    (w/click add-button)
    (w/wait-for combobox-input)
    (util/wait-timeout 700)
    (is (true? (w/eval-js (str "() => document.activeElement === document.querySelector('" combobox-input "')")))
        "focus lands in the Add property search input")
    {:before before :after (flow)}))

(def ^:private record-eases-js
  "Records the dialog body's scrollTop in each painted frame, stamped with the
  frame's time: its animation frame timestamp, the clock
  `scroll-making-room!` eases on, so neither the frames' rate nor Playwright's
  round trips skew it. Read in a ResizeObserver callback, which runs after
  the frame's animation frame callbacks (the ease's step among them) and its
  layout, before paint: its scrollTop, and which eases are still under way
  (`easing`, their ids): their step that frame fell short of its end, which
  a scrollTop on whole pixels can reach a frame or more before. And, on the
  same clock, when each ease is triggered (`window.__apEaseStarts`, by id).

  Read from the page's own web APIs, so a release build (advanced
  compilation, no app namespaces on `window`) is timed as a dev build is:
  `requestAnimationFrame`, `cancelAnimationFrame` and `Element.scrollTo` are
  wrapped, test-only, to watch the callbacks frames are asked for, and
  nothing else about them changes. An ease (`scroll-making-room!`) asks for
  a frame as it is triggered, just after it takes its start time, and in
  each frame its callback steps the body (`scrollTo`, `behavior: instant`)
  and asks for the next frame as long as it falls short of its end. So a
  callback that steps the body is an ease's: it was triggered when that
  callback was first asked for, and it is under way while that callback
  waits for a frame (asked for, neither run nor cancelled since). Starting
  it again starts over; `stop-eases-js` stops it and unwraps them."
  (str "() => {
          if (window.__apEaseStop) window.__apEaseStop();
          const body = () => document.querySelector(\"" dialog " [data-popup-boundary]\");
          const raf = window.requestAnimationFrame;
          const caf = window.cancelAnimationFrame;
          const scrollTo = Element.prototype.scrollTo;
          // Each callback a frame is asked for: when it first was, and how
          // many frames it waits for.
          const callbacks = new WeakMap();
          const waiting = new Map();
          const eases = [];
          const starts = window.__apEaseStarts = [];
          let running = null;
          window.requestAnimationFrame = function (cb) {
            if (typeof cb !== 'function') return raf.call(window, cb);
            let c = callbacks.get(cb);
            if (!c) callbacks.set(cb, c = {at: performance.now(), waits: 0, ease: null});
            const id = raf.call(window, function (ts) {
              waiting.delete(id);
              c.waits--;
              const outer = running;
              running = {stepped: false};
              try {
                return cb.call(this, ts);
              } finally {
                if (running.stepped && c.ease == null) {
                  c.ease = starts.length;
                  starts.push(c.at);
                  eases.push(c);
                }
                running = outer;
              }
            });
            c.waits++;
            waiting.set(id, c);
            return id;
          };
          window.cancelAnimationFrame = function (id) {
            const c = waiting.get(id);
            if (c) {
              waiting.delete(id);
              c.waits--;
            }
            return caf.call(window, id);
          };
          Element.prototype.scrollTo = function (...args) {
            if (running && args[0] && args[0].behavior === 'instant' && this === body()) running.stepped = true;
            return scrollTo.apply(this, args);
          };
          const probe = document.createElement('div');
          probe.style.cssText = 'position:fixed;left:-40px;top:0;width:1px;height:1px;pointer-events:none';
          document.body.appendChild(probe);
          const samples = window.__apEase = [];
          let frameTs = null, n = 0, stopped = false;
          const observer = new ResizeObserver(() => {
            const b = body();
            if (b && frameTs != null && samples.length < 5000
                && (!samples.length || samples[samples.length - 1].ts !== frameTs)) {
              samples.push({ts: frameTs, scroll: b.scrollTop,
                            easing: eases.filter(c => c.waits > 0).map(c => c.ease)});
            }
          });
          observer.observe(probe);
          // On the unwrapped requestAnimationFrame: not a callback to watch
          const tick = ts => {
            if (stopped) return;
            frameTs = ts;
            probe.style.width = (++n % 2 + 1) + 'px';
            raf.call(window, tick);
          };
          window.__apEaseStop = () => {
            stopped = true;
            observer.disconnect();
            probe.remove();
            window.requestAnimationFrame = raf;
            window.cancelAnimationFrame = caf;
            Element.prototype.scrollTo = scrollTo;
            window.__apEaseStop = null;
          };
          raf.call(window, tick);
        }"))

(def ^:private stop-eases-js
  "() => { if (window.__apEaseStop) window.__apEaseStop(); }")

(defn- eases
  "The painted frames `record-eases-js` has recorded."
  []
  (vec (w/eval-js "() => window.__apEase || []")))

(defn- ease-starts
  "When the eases `record-eases-js` saw were triggered, on the frames' clock,
  by id."
  []
  (vec (w/eval-js "() => window.__apEaseStarts || []")))

(defn- assert-eased-scroll
  "A scroll that made room in the painted frames `fs` (`eases`) eased there
  over several frames in about 150-200ms, or, with reduced motion, was there
  in a single frame. Timed in the page, on the frames' own clock. The cap
  holds it to no more than from the first frame it moved in to the frame it
  settled in. The floor holds it to no less than from its trigger (stamped in
  the page, `record-eases-js`) to the last painted frame it was still under
  way in: it was still easing then, so it took longer than that, whatever
  frames a busy machine paints. Its steps show only in frames painted as it
  eases: fewer than 3 fail, or, under load (LOGSEQ_E2E_UNDER_LOAD=1), are a
  logged, counted skip. Its floor is read from its own bounds, whatever the
  frames: under way 100ms or more after its trigger passes; over by (the
  first frame it was over in) within 100ms fails, under load too; between
  them it is open: a fail, or under load a logged, counted skip.

  Its rejection of a too-short ease is proven at idle, without
  LOGSEQ_E2E_UNDER_LOAD, where every open bracket fails. Under the opt-in
  the floor is informational: a bracket can be open by construction, as for
  a 60ms ease triggered at 0ms with frames at 25ms (still easing) and 125ms
  (over), which the steps' guard skips too and the cap passes. So CI runs it
  without the opt-in, which `report-ease-skips` enforces.

  On a contended host, which a shared CI runner can be, the hypervisor
  starves the browser of frames: `steal` is the host CPU steal read around
  this ease (`steal-during`). Above `contended-steal-pct` (5%), fewer than
  3 frames, and an open bracket, are a contended-host skip: counted on
  their own for the summary, logged with the steal, the ease, its frames and
  its bracket, and never a pass (no assertion is made). Over by within
  100ms, or no trigger seen, fail whatever the steal, and the cap is as it
  is. At 5% or less, or where steal can't be read (not Linux), every open
  bracket fails, as at idle: the idle guarantee holds on an uncontended
  runner, and on a contended one an open bracket shows as a skip, not as a
  pass."
  [what instant? steal fs]
  (let [fs (vec fs)
        scrolls (mapv #(get % "scroll") fs)
        start (first scrolls)
        end (peek scrolls)
        moved (filter #(not= (scrolls (dec %)) (scrolls %)) (range 1 (count scrolls)))
        steps (count (distinct (remove (hash-set start end) scrolls)))]
    (when (and start end (> (- end start) 4))
      (if instant?
        (is (zero? steps) (str what ": with reduced motion the body is there at once, " (pr-str (distinct scrolls))))
        (let [ts #(get (fs %) "ts")
              settled (ts (last moved))
              at-most (- settled (ts (first moved)))
              painted (inc (- (last moved) (first moved)))
              ;; Its trigger: the last before the first frame it moved in,
              ;; and its id.
              [ease started] (->> (ease-starts)
                                  (map-indexed vector)
                                  (filter #(< (second %) (ts (first moved))))
                                  (sort-by second)
                                  last)
              ;; Whether it was still under way in the painted frame `i`
              ;; (with no trigger seen, whether any ease was).
              easing? (fn [i]
                        (let [ids (get (fs i) "easing")]
                          (if ease (some #(== ease %) ids) (seq ids))))
              ;; The last painted frame, from the first it moved in, it was
              ;; still under way in.
              still-moving (last (take-while easing? (range (first moved) (count fs))))
              at-least (when (and started still-moving) (- (ts still-moving) started))
              ;; The first painted frame, from the first it moved in, it was
              ;; over by: it took no longer than to then.
              over (first (remove easing? (range (first moved) (count fs))))
              at-most-eased (when (and started over) (- (ts over) started))
              timing (str "it moved over the frames at ms "
                          (pr-str (map #(Math/round (double (- (ts %) (ts (dec (first moved))))))
                                       (range (first moved) (inc (last moved)))))
                          " after it last rested")
              ;; Neither under way 100ms or more after its trigger, nor over
              ;; by within 100ms: its frames leave its floor open.
              floor-open? (and started
                               (not (and at-least (>= at-least 100)))
                               (not (and at-most-eased (< at-most-eased 100))))
              contended (when (contended? steal)
                          (str (steal-str steal) " around it, above " contended-steal-pct "%: " what ", a "
                               (- end start) "px scroll, " painted " frames painted as it eased, "
                               (if started
                                 (str "still under way "
                                      (if at-least (str (Math/round (double at-least)) "ms") "in no painted frame")
                                      " and over by "
                                      (if at-most-eased (str (Math/round (double at-most-eased)) "ms") "no painted frame")
                                      " after it was triggered")
                                 "no trigger seen")
                               ", " timing))]
          ;; Its steps show only in the frames the browser paints while it
          ;; eases: 2 of them take 3 frames. A busy machine can paint fewer,
          ;; and so can a contended host (steal above 5% around the ease).
          (cond
            (and under-load? (< painted 3))
            (do (swap! *ease-skips update :steps inc)
                (println (str "EASE STEPS UNCHECKED, under load: " what ", a " (- end start) "px scroll, "
                              painted " frames painted as it eased, " timing)))

            (and contended (< painted 3))
            (do (swap! *contended-skips update :steps inc)
                (println (str "CONTENDED-HOST SKIP, ease steps unchecked, not a pass: " contended)))

            :else
            (do
              (is (>= painted 3)
                  (str what ": the browser painted " painted " frames as the body eased, 3 show 2 steps"
                       " (unchecked only under load, LOGSEQ_E2E_UNDER_LOAD=1, or with host CPU steal above "
                       contended-steal-pct "% around it, "
                       (if (:pct steal) (str (steal-str steal) " around it") "host CPU steal can't be read")
                       "), " timing))
              (is (>= steps 2) (str what ": the body eases there over frames, " (pr-str (distinct scrolls)) ", " timing))))
          (is (<= at-most 330) (str what ": in about 150-200ms, not more, took "
                                    (Math/round (double at-most)) "ms from the frame it first moved in, " timing))
          ;; The floor is read from its own bounds, whatever frames show
          ;; its steps: under way 100ms or more after it was triggered, it
          ;; passes; over by within 100ms, it was too short, and fails,
          ;; under load too; between them, the frames leave it open: under
          ;; load (LOGSEQ_E2E_UNDER_LOAD=1) unchecked, counted, else a fail.
          ;; So its rejection of a too-short ease is proven at idle only:
          ;; under load a 60ms ease with frames at 25ms (still easing) and
          ;; 125ms (over) is open by construction, and the floor is but
          ;; informational. The idle guarantee rests on CI running without
          ;; the opt-in, which `report-ease-skips` enforces.
          ;; On a contended host (host CPU steal above 5% around this ease,
          ;; read from /proc/stat, so never inferred from its timing) an
          ;; open floor is a contended-host skip: counted apart, logged with
          ;; the steal and the bracket, never a pass. Over by within 100ms,
          ;; or no trigger seen, fails whatever the steal. At 5% or less,
          ;; or unread (not Linux), an open floor fails, as at idle.
          (cond
            (and under-load? floor-open?)
            (do (swap! *ease-skips update :floor inc)
                (println (str "EASE FLOOR UNCHECKED, under load: " what ", a " (- end start) "px scroll, "
                              painted " frames painted as it eased, still under way "
                              (some-> at-least double Math/round) "ms and over by "
                              (some-> at-most-eased double Math/round) "ms after it was triggered, " timing)))

            (and contended floor-open?)
            (do (swap! *contended-skips update :floor inc)
                (println (str "CONTENDED-HOST SKIP, ease floor open, not a pass: " contended)))

            :else
            (is (and at-least (>= at-least 100))
                (str what ": in about 150-200ms, not less, still easing "
                     (some-> at-least double Math/round) "ms after it was triggered"
                     ", over by " (some-> at-most-eased double Math/round) "ms"
                     (when-not started " (no trigger seen)") (when-not still-moving " (no frame painted while under way)")
                     ", triggered " (some-> started (- (ts (dec (first moved)))) double Math/round)
                     "ms after the frame it last rested in, " timing ", "
                     (if (:pct steal) (str (steal-str steal) " around it") "host CPU steal can't be read")))))))))

(defn- open-list!
  "Does `act!`, which opens a list from the new property's toolbar, waits
  for `selector` and for the body to make room, and checks it did so by
  the rule, eased, the host CPU steal read around it: from before `act!`
  to after the frames checked are read. Returns `{:before :after}`."
  [what instant? selector act!]
  (let [before (flow)
        n (count (eases))
        [[after fs] steal] (steal-during #(do (act!)
                                              (w/wait-for selector)
                                              (util/wait-timeout 800)
                                              [(flow) (drop (max 0 (dec n)) (eases))]))]
    (assert-room-rule what before after)
    (assert-eased-scroll what instant? steal fs)
    {:before before :after after}))

(defn- choose-new-property-name!
  "Types `property` and picks its New option: the property's toolbar, its
  type list open. Returns the type list's `{:before :after}`."
  [property instant?]
  (util/press-seq property {:delay 20})
  (open-list! (str property ", type list") instant? ".ls-property-type-options [role=option]"
              #(w/click (str popup " .menu-link:has-text('New option')"))))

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
  "Once the property has landed the body is where the lists took it: never
  scrolled back, the rows above where they were as its toolbar closed."
  [property opened]
  (let [{:strs [scroll]} (flow)
        fs (frames)
        backs (->> (partition 2 1 fs)
                   (filter (fn [[a b]] (< (get b "scroll") (- (get a "scroll") 0.5))))
                   (map (fn [[a b]] [(get a "scroll") (get b "scroll")])))
        first-row #(-> % (get "rows") first (get "t"))]
    (is (empty? backs) (str property ": the body never scrolls back, " (pr-str backs)))
    (is (>= scroll (- (get-in opened [:after "scroll"]) 0.5))
        (str property ": it stays scrolled where the combobox took it, " (pr-str {:opened (get-in opened [:after "scroll"]) :now scroll})))
    (is (< (Math/abs (double (- (first-row (last fs)) (first-row (last (filter #(get % "toolbar") fs)))))) 1)
        (str property ": the rows above stay where they were"))))

(defn- add-property!
  "Adds `property` from + Add property: opens the combobox, names the
  property, and `(pick-type!)` goes on from its type list. Checks at each
  list that the body made room by the rule (`check-room?` false: not for an
  ordinary combobox), eased or at once (`instant?`), the host CPU steal read
  around each ease (`steal-during`, from before its trigger to after the
  frames checked are read), and that the property
  lands in place. Returns `{:open :type ...}`, where things were before and
  after each list opened, merged with what `pick-type!` returns."
  [property pick-type! {:keys [instant? check-room?] :or {check-room? true}}]
  (bring-add-button-into-view!)
  (w/eval-js record-frames-js)
  (w/eval-js record-eases-js)
  (let [[[opened fs] steal] (steal-during #(let [opened (open-add-property!)]
                                             [opened (when check-room? (eases))]))]
    (when check-room?
      (assert-room-rule property (:before opened) (:after opened))
      (assert-eased-scroll property instant? steal fs))
    (let [typed (choose-new-property-name! property instant?)
          _ (assert-toolbar-on-its-row property)
          more (pick-type! instant?)]
      (assert-landed-in-place property)
      (assert-stayed property opened)
      (assert-no-frame-out-of-place property)
      (w/eval-js stop-eases-js)
      (merge {:open opened :type typed} more))))

(defn- add-date-property!
  ([property] (add-date-property! property {}))
  ([property opts]
   (add-property! property
                  (fn [_]
                    (w/click ".ls-property-type-options .ls-property-type-option-name:text-is('Date')")
                    nil)
                  opts)))

(defn- add-node-property!
  "Adds `property` as a Node property tagged `tag`, as `add-property!` does;
  `(on-type-list)`, if given, once its type list has made room, before Node
  is picked."
  ([property tag] (add-node-property! property tag {}))
  ([property tag {:keys [on-type-list] :as opts}]
   (add-property! property
                  (fn [instant?]
                    (when on-type-list (on-type-list))
                    (let [tags (open-list! (str property ", tag chooser") instant? ".ls-property-tag-filter .menu-link"
                                           #(w/click ".ls-property-type-options .ls-property-type-option-name:text-is('Node')"))]
                      (util/press-seq tag {:delay 20})
                      (w/click (str ".ls-property-tag-filter .menu-link:has-text('" tag "')"))
                      {:tag tags}))
                  opts)))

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

(def ^:private hold-creation-js
  "Holds a new property's creation (an `:upsert-property` outliner op with no
  property yet) for `ms`, as a slow save would; `window.__e2eCreated` counts
  the ones done. Held on its way to the DB worker, from the page's own web
  API, so a release build (no app namespaces on `window`) is held as a dev
  build is: `Worker.postMessage` is wrapped, test-only, to send the request
  that applies it (Comlink's, `thread-api/apply-outliner-ops`, its ops in
  transit) `ms` late, and to count the worker's answer to it. Every other
  message goes as it came. `release-creation-js` puts it back."
  "(ms) => {
     const post = window.__e2ePostMessage || Worker.prototype.postMessage;
     window.__e2ePostMessage = post;
     window.__e2eCreated = 0;
     // [':upsert-property', [null, ...]] anywhere in the ops
     const creates = x => Array.isArray(x)
       && ((x[0] === '~:upsert-property' && Array.isArray(x[1]) && x[1][0] === null) || x.some(creates));
     const creation = m => {
       const [method, args] = (m && m.type === 'APPLY' && Array.isArray(m.argumentList) ? m.argumentList : [])
         .map(a => a && a.value);
       if (method !== 'thread-api/apply-outliner-ops' || typeof args !== 'string') return false;
       try { return creates(JSON.parse(args)); } catch (e) { return false; }
     };
     Worker.prototype.postMessage = function (message, ...rest) {
       if (!creation(message)) return post.call(this, message, ...rest);
       const worker = this;
       const answered = e => {
         if (!e.data || e.data.id !== message.id) return;
         worker.removeEventListener('message', answered);
         // Comlink's answer: RAW for a value, HANDLER for a throw
         if (e.data.type === 'RAW') window.__e2eCreated++;
       };
       worker.addEventListener('message', answered);
       setTimeout(() => post.call(worker, message, ...rest), ms);
     };
   }")

(def ^:private release-creation-js
  "() => {
     if (window.__e2ePostMessage) {
       Worker.prototype.postMessage = window.__e2ePostMessage;
       delete window.__e2ePostMessage;
     }
   }")

(defn- q-titles
  "The titles a Datalog `query` (a string, finding `[?t ...]`) gives."
  [query]
  (set (w/eval-js "async (q) => (await logseq.api.datascript_query(q)) || []" query)))

(defn- tag-properties
  "The titles of the properties the tag titled `tag` has of its own."
  [tag]
  (q-titles (str "[:find [?t ...] :where [?c :block/title \"" tag "\"]"
                 " [?c :logseq.property.class/properties ?p] [?p :block/title ?t]]")))

(defn- properties-titled
  "The titles of the properties whose title ends with `sfx`."
  [sfx]
  (set (filter #(string/ends-with? % sfx)
               (q-titles "[:find [?t ...] :where [?p :block/tags :logseq.class/Property] [?p :block/title ?t]]"))))

(defn- exit-while-created!
  "Names `property` from + Add property and picks `type` while its creation
  is held (`hold-creation-js`), then `(exit!)` before it is created. Returns
  once it has been, and has had time to join the tag."
  [property type exit!]
  (bring-add-button-into-view!)
  (w/click add-button)
  (w/wait-for combobox-input)
  (util/wait-timeout 300)
  (util/press-seq property {:delay 20})
  (w/click (str popup " .menu-link:has-text('New option')"))
  (w/wait-for ".ls-property-type-options [role=option]")
  (w/eval-js hold-creation-js (int 1500))
  (try
    (w/click (str ".ls-property-type-options .ls-property-type-option-name:text-is('" type "')"))
    (util/wait-timeout 300)
    (exit!)
    (w/wait-for-not-visible ".ls-property-add.is-toolbar")
    (is (zero? (w/eval-js "() => window.__e2eCreated"))
        (str property ": its toolbar closed while it was being created"))
    (loop [n 0]
      (when (and (zero? (w/eval-js "() => window.__e2eCreated")) (< n 60))
        (util/wait-timeout 100)
        (recur (inc n))))
    (is (= 1 (w/eval-js "() => window.__e2eCreated")) (str property ": created"))
    (util/wait-timeout 1000)
    (finally
      (w/eval-js release-creation-js))))

(defn- scrolled
  [{:keys [before after]}]
  (Math/round (double (- (get after "scroll") (get before "scroll")))))

(defn- repro!
  "The tag dialog for `Intern<sfx>`, extending `Person<sfx>` (Company, Role,
  Email), then Start date (Date) and Mentor (Node, tagged Person). Returns
  `[start-date mentor]`, as `add-property!` does."
  ([sfx] (repro! sfx {}))
  ([sfx opts]
   (let [person (setup! sfx)
         a (add-date-property! (str "Start date " sfx) opts)
         b (add-node-property! (str "Mentor " sfx) person opts)]
     (k/esc)
     (w/wait-for-not-visible dialog)
     [a b])))

(deftest add-property-in-the-tag-dialog-at-1440x900
  (testing "Add property opens below its row, the body scrolling just enough for its whole list with the heading in view, its toolbar on the row it adds"
    (with-viewport
      1440 900
      (fn []
        (let [[a b] (repro! "Lp")]
          (doseq [[what opened] [["Start date" (:open a)] ["Mentor" (:open b)]]]
            (is (get-in opened [:after "whole"]) (str what ": its whole list shows"))
            (is (heading-in? (:after opened)) (str what ": with the heading in view")))
          (is (heading-in? (get-in b [:tag :after])) "the heading stays in view to the last list"))))))

(deftest add-property-stops-at-the-heading-at-1280x800
  (testing "short of room for Add property's whole list, the body scrolls up to the heading's letters and the list is sized to the room left; the type list's 5 rows take it past the heading"
    (with-viewport
      1280 800
      (fn []
        (let [[a b] (repro! "Hd")
              {:strs [whole rows ink body]} (get-in a [:open :after])]
          (is (not whole) "Start date: its whole list wouldn't fit with the heading in view")
          (is (heading-in? (get-in a [:open :after])) "Start date: the heading's letters stay in view")
          (is (< (- ink (get body "t")) 1.5) (str "Start date: the body scrolled up to them, " (pr-str {:ink ink :body body})))
          (is (>= rows 5) (str "Start date: its list shows " rows " rows, 5 or more"))
          (is (pos? (scrolled (:type a))) "Start date: its type list scrolls the body for its first 5 rows")
          (is (not (heading-in? (get-in a [:type :after]))) "Start date: they take it past the heading")
          (is (zero? (scrolled (:open b))) "Mentor: past the heading, its list has 5 rows and more without a scroll")
          (is (>= (get-in b [:open :after "rows"]) 5) "Mentor: its list shows 5 rows or more"))))))

(deftest add-property-at-once-with-reduced-motion-at-1280x800
  (testing "with reduced motion the body makes room in one frame"
    (with-reduced-motion
      #(with-viewport 1280 800 (fn [] (repro! "Rm" {:instant? true}))))))

(def ^:private type-list-viewport ".ls-property-type-options [data-radix-select-viewport]")

(defn- type-list-scroll
  []
  (w/eval-js (str "() => document.querySelector(\"" type-list-viewport "\").scrollTop")))

(deftest add-property-type-list-scrolled-at-1596x918
  (testing "scrolling the type list scrolls neither the body nor the list back, and the tag chooser after it has the body scroll only for its first 5 rows"
    (with-viewport
      1596 918
      (fn []
        (let [sfx "Ws"
              person (setup! sfx)]
          ;; It opens the ordinary way, below the row: no room to check
          (add-date-property! (str "Start date " sfx) {:check-room? false})
          (add-node-property!
           (str "Mentor " sfx) person
           {:on-type-list
            (fn []
              (let [scroll (get (flow) "scroll")]
                (.hover (w/-query type-list-viewport))
                (.wheel (.mouse (w/get-page)) 0 120)
                (util/wait-timeout 800)
                (is (= scroll (get (flow) "scroll"))
                    (str "the body stays where the type list took it, " (pr-str {:then scroll :now (get (flow) "scroll")})))
                (is (pos? (type-list-scroll)) "the type list stays scrolled")
                ;; Scrolled down, a select shows a button to scroll back up
                (is (w/visible? ".ls-property-type-options .ui__select-up-button")
                    "the type list shows its button to scroll back up")))})
          (k/esc)
          (w/wait-for-not-visible dialog))))))

(defn- with-type-list-zoom
  "Does `(f)` with the type list held at `zoom` (a scale) all the time it
  shows, as it is drawn in one frame of its zoom-in; 1: none, as once its
  zoom has ended (a busy page measures it then)."
  [zoom f]
  (w/eval-js "(zoom) => {
                const s = document.createElement('style');
                s.id = 'e2e-type-list-zoom';
                s.textContent = '.ls-property-type-options.ui__select-content { animation: none !important; transform: scale(' + zoom + ') !important; }';
                document.head.appendChild(s);
              }"
             (str zoom))
  (try
    (f)
    (finally
      (w/eval-js "() => document.getElementById('e2e-type-list-zoom')?.remove()"))))

(deftest add-property-type-list-room-whatever-its-zoom-at-1440x900
  (testing "the body scrolls for the type list's first 5 rows by the same px whichever frame of its zoom-in it is measured in"
    (with-viewport
      1440 900
      (fn []
        (let [scrolls (mapv (fn [[i zoom]]
                              (with-type-list-zoom
                                zoom
                                #(let [sfx (str "Z" i)
                                       _person (setup! sfx)
                                       {:keys [type]} (add-date-property! (str "Start date " sfx))]
                                   (k/esc)
                                   (w/wait-for-not-visible dialog)
                                   [zoom (scrolled type)])))
                            (map-indexed vector [1 0.95 0.95568]))]
          (is (pos? (second (first scrolls))) (str "the type list scrolls the body, " (pr-str scrolls)))
          (is (apply = (map second scrolls)) (str "by the same px at each zoom, " (pr-str scrolls))))))))

(defn- painted-scrolls
  "Does `(f)`, recording the painted frames: the body's scrolls in them, as
  `painted-scrolls-js` gives them."
  [f]
  (w/eval-js record-painted-frames-js)
  (f)
  (w/eval-js painted-scrolls-js))

(defn- assert-popups-move-with-the-row-eased-and-at-once
  "`(flow! sfx opts)`, as `repro!`, eased, then with reduced motion (`sfx`
  ending in e and i): the popups opened from + Add property move with the row
  in each painted frame the body scrolls in."
  [sfx flow!]
  (assert-popups-move-with-the-row "eased" false (painted-scrolls #(flow! (str sfx "e") {})))
  (with-reduced-motion
    #(assert-popups-move-with-the-row "at once" true
                                      (painted-scrolls (fn [] (flow! (str sfx "i") {:instant? true}))))))

(deftest add-property-popups-move-with-their-row-at-1596x918
  (testing "as the body scrolls for the second Add property and its type list, the combobox and the type list move with the row in the same frame"
    (with-viewport
      1596 918
      (fn []
        (assert-popups-move-with-the-row-eased-and-at-once
         "G"
         (fn [sfx opts]
           (let [person (setup! sfx)]
             ;; It opens the ordinary way, below the row: no room to check
             (add-date-property! (str "Start date " sfx) (assoc opts :check-room? false))
             (add-node-property! (str "Mentor " sfx) person opts)
             (k/esc)
             (w/wait-for-not-visible dialog))))))))

(deftest add-property-popups-move-with-their-row-at-1280x800
  (testing "as the body scrolls for Add property and the type lists, the combobox, the toolbar and the type list move with the row in the same frame"
    (with-viewport 1280 800 #(assert-popups-move-with-the-row-eased-and-at-once "F" repro!))))

(deftest add-property-unchanged-at-1596x1200
  (testing "with room enough, the body doesn't scroll"
    (with-viewport
      1596 1200
      (fn []
        (let [[a b] (repro! "Lg")]
          (is (= [0 0 0 0 0] (map scrolled [(:open a) (:type a) (:open b) (:type b) (:tag b)]))
              "no scroll for either property, nor their lists"))))))

(deftest add-property-lists-shrink-in-a-short-dialog-at-1280x440
  (testing "where 5 rows don't fit below the heading, the body scrolls past it for them; where they can't fit at all, the lists are sized to the room left, below their rows"
    (with-viewport
      1280 440
      (fn []
        (let [sfx "Sh"
              _person (setup! sfx)
              {:keys [open type]} (add-date-property! (str "Start date " sfx))
              {:strs [rows fifthGap] :as opened} (:after open)
              typed (:after type)]
          (is (not (heading-in? opened)) "Add property: the body scrolled past the heading")
          (is (and (= 5 rows) (< -0.5 fifthGap 1.5))
              (str "Add property: just as far as its first 5 rows take, " (pr-str {:rows rows :fifth-gap fifthGap})))
          (is (not (at-top? opened)) "Add property: no further, the row below the top")
          (is (at-top? typed) "the type list: the body scrolled as far as it goes, the row at the top")
          (is (< 0 (get typed "rows") 5)
              (str "the type list: sized to the room left, fewer than 5 types show, " (get typed "rows") " do"))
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
          (let [b (add-node-property! (str "Mentor " sfx) person)]
            (is (pos? (scrolled (:open b))) "the second Add property scrolls the body to fit"))
          (k/esc)
          (w/wait-for-not-visible dialog))))))

(def ^:private ghost-selector ".ls-add-property-morph-ghost")

(def ^:private ghost-a11y-probe-js
  "Takes, in the page, what the still copy of the closing combobox shows to
  assistive tech and to automation as it is added to the page (the frame it
  shows in): the ids, roles and ARIA relationships it carries (on its root and
  in its subtree), its root's `aria-hidden`, `inert` and `pointer-events`, and
  the dialogs and ids in the page, in and out of it. Then holds the copy in
  the page, faded or not, for checks made from outside it (an accessibility
  query), however long they take: its `remove` waits for
  `window.__e2eGhostRelease()`."
  (str "() => {
          window.__e2eGhostA11y = null;
          window.__e2eGhostRelease = null;
          const attrs = ['id', 'role', 'aria-controls', 'aria-activedescendant', 'aria-labelledby',
                         'aria-describedby', 'aria-expanded', 'aria-selected', 'aria-modal', 'aria-haspopup'];
          const label = el => el.tagName.toLowerCase() + '.' + (el.getAttribute('class') || '').split(/\\s+/)[0];
          const seen = ghost => {
            const carried = [ghost, ...ghost.querySelectorAll('*')].flatMap(el =>
              attrs.filter(a => el.hasAttribute(a)).map(a => label(el) + '[' + a + '=' + el.getAttribute(a) + ']'));
            const ids = [...document.querySelectorAll('[id]')].map(e => e.id);
            const dialogs = [...document.querySelectorAll('[role=dialog]')];
            return {
              carried,
              rootAttributes: Object.fromEntries([...ghost.attributes].filter(a => a.name !== 'style' && a.name !== 'class')
                                                                      .map(a => [a.name, a.value])),
              ariaHidden: ghost.getAttribute('aria-hidden'),
              inert: ghost.inert,
              pointerEvents: getComputedStyle(ghost).pointerEvents,
              inlinePointerEvents: ghost.style.pointerEvents,
              duplicateIds: ids.filter((id, i) => ids.indexOf(id) !== i),
              dialogsInGhost: dialogs.filter(d => ghost.contains(d)).length,
              dialogsOutside: dialogs.filter(d => !ghost.contains(d)).map(label)
            };
          };
          const observer = new MutationObserver(records => {
            for (const r of records) {
              for (const n of r.addedNodes) {
                if (n.classList && n.classList.contains('" (subs ghost-selector 1) "')) {
                  observer.disconnect();
                  // Test-only override: the copy lives well under a second and
                  // each Playwright call takes 100ms or more (slow-mo), more on a
                  // busy machine, so it could be gone before getByRole counts the
                  // dialogs. Its own remove (the app's only way to take it out)
                  // waits until the test releases it; nothing else about it
                  // changes, and the release removes it if the app asked.
                  let removeAsked = false;
                  n.remove = () => { removeAsked = true; };
                  window.__e2eGhostRelease = () => {
                    delete n.remove;
                    if (removeAsked) n.remove();
                    return removeAsked;
                  };
                  window.__e2eGhostA11y = seen(n);
                  return;
                }
              }
            }
          });
          observer.observe(document.body, {childList: true});
        }"))

(defn- wait-for-js
  "Waits for the page function `js` (given `arg`) to return a truthy value,
  checked in the page every animation frame, for up to `timeout-ms`."
  [js arg timeout-ms]
  (.dispose (.waitForFunction (w/get-page) js arg
                              (doto (com.microsoft.playwright.Page$WaitForFunctionOptions.)
                                (.setTimeout (double timeout-ms))))))

(defn- ghost-in-page?
  []
  (w/eval-js (str "() => !!document.querySelector('" ghost-selector "')")))

(deftest add-property-still-copy-is-invisible-to-assistive-tech-at-1596x918
  (testing "while the closing combobox's still copy fades, it has no id, role or ARIA relationship, is hidden and inert, and the page has one dialog"
    (with-viewport
      1596 918
      (fn []
        (let [sfx "Ar"
              property (str "Start date " sfx)]
          (setup! sfx)
          (bring-add-button-into-view!)
          (w/eval-js record-frames-js)
          (w/click add-button)
          (w/wait-for combobox-input)
          (util/wait-timeout 700)
          (util/press-seq property {:delay 20})
          (w/click (str popup " .menu-link:has-text('New option')"))
          (w/wait-for ".ls-property-type-options [role=option]")
          (util/wait-timeout 800)
          ;; Holds the copy's removal (a test-only override of its `remove`)
          ;; until the `finally` below: getByRole runs from outside the page.
          (w/eval-js ghost-a11y-probe-js)
          (try
            (w/click ".ls-property-type-options .ls-property-type-option-name:text-is('Date')")
            (wait-for-js "() => !!window.__e2eGhostA11y" nil 20000)
            (let [seen (w/eval-js "() => window.__e2eGhostA11y")
                  _ (w/wait-for (str dialog " .property-pair:has-text('" property "')"))
                  shown? (ghost-in-page?)
                  dialogs (.count (.getByRole (w/get-page) com.microsoft.playwright.options.AriaRole/DIALOG))
                  still-there? (ghost-in-page?)]
              (is (some? seen) "the still copy shows")
              (is (and shown? still-there?) "and is in the page for the checks that follow")
              (is (empty? (get seen "carried"))
                  (str "no id, role or ARIA relationship in the still copy, its root carried "
                       (pr-str (get seen "rootAttributes")) ", all: " (pr-str (get seen "carried"))))
              (is (= "true" (get seen "ariaHidden")) "the still copy is aria-hidden")
              (is (true? (get seen "inert")) "the still copy is inert")
              (is (= "none" (get seen "pointerEvents"))
                  (str "the still copy takes no pointer events, its own style says " (pr-str (get seen "inlinePointerEvents"))))
              (is (empty? (get seen "duplicateIds")) (str "no id twice in the page, " (pr-str (get seen "duplicateIds"))))
              (is (zero? (get seen "dialogsInGhost")) "no dialog role in the still copy")
              (is (= ["div.ui__dialog-content"] (get seen "dialogsOutside"))
                  (str "the only dialog outside the still copy is the real one, " (pr-str (get seen "dialogsOutside"))))
              (is (= 1 dialogs) "assistive tech finds one dialog while the still copy shows"))
            (finally
              (w/eval-js "() => window.__e2eGhostRelease && window.__e2eGhostRelease()")))
          (w/wait-for-not-visible ghost-selector)
          (k/esc)
          (w/wait-for-not-visible dialog))))))

(def ^:private ghost-fade-probe-js
  "Records each still copy of the closing combobox: when it starts to fade
  (`is-leaving`) and when it leaves the page (exact, from mutations), and its
  computed opacity every animation frame in between. With `stall?`, every
  copy's fade is made to last 1000s, as a fade that never ends. Also counts
  the page's errors and unhandled rejections."
  "(stall) => {
     window.__e2eGhostStall = stall;
     if (window.__e2eGhosts) return;
     const ghosts = window.__e2eGhosts = [];
     const errors = window.__e2eGhostErrors = [];
     addEventListener('error', e => errors.push(String(e.message)));
     addEventListener('unhandledrejection', e => errors.push(String(e.reason)));
     const seen = new Map();
     const track = g => {
       if (!seen.has(g)) {
         const w = {opacities: []};
         seen.set(g, w);
         ghosts.push(w);
         if (window.__e2eGhostStall) g.style.setProperty('transition-duration', '1000s');
       }
       return seen.get(g);
     };
     const isGhost = n => n.classList && n.classList.contains('ls-add-property-morph-ghost');
     new MutationObserver(records => {
       for (const r of records) {
         if (r.type === 'attributes') {
           if (isGhost(r.target) && r.target.classList.contains('is-leaving')) {
             const w = track(r.target);
             if (w.leavingAt == null) w.leavingAt = performance.now();
           }
         } else {
           r.addedNodes.forEach(n => isGhost(n) && track(n));
           r.removedNodes.forEach(n => {
             if (isGhost(n)) {
               const w = track(n);
               w.removedAt = performance.now();
               w.removes = (w.removes || 0) + 1;
             }
           });
         }
       }
     }).observe(document.body, {childList: true, subtree: true, attributes: true, attributeFilter: ['class']});
     const frame = () => {
       for (const [g, w] of seen) {
         if (g.isConnected && w.leavingAt != null) w.opacities.push(parseFloat(getComputedStyle(g).opacity));
       }
       requestAnimationFrame(frame);
     };
     requestAnimationFrame(frame);
   }")

(def ^:private ghost-fade-js
  "The fade of the `n`th still copy since the probe was set up: ms from
  `is-leaving` to leaving the page, the opacity of the last frame it was in
  the page for, the frames it faded over, and the page's errors so far."
  "(n) => {
     const w = window.__e2eGhosts[n];
     if (!w) return null;
     const os = w.opacities;
     return {
       leaving: w.leavingAt != null,
       removed: w.removedAt != null,
       removes: w.removes || 0,
       ms: w.removedAt != null && w.leavingAt != null ? w.removedAt - w.leavingAt : null,
       lastOpacity: os.length ? os[os.length - 1] : null,
       fadeFrames: os.filter(o => o > 0.02 && o < 0.98).length,
       errors: window.__e2eGhostErrors
     };
   }")

(def ^:private add-property-morph-ghost-linger-ms
  "How long a still copy whose fade never ends stays at most (property.cljs)."
  2000)

(defn- set-animation-rate!
  "Runs the page's CSS animations and transitions at `rate`, through the
  DevTools protocol, as the video recorder does (it leaves timers be); at 1
  the protocol's animation domain is off again. The document's timeline stays
  behind the clock by the time it ran slow: reload the page after."
  [^com.microsoft.playwright.CDPSession cdp rate]
  (.send cdp "Animation.enable")
  (.send cdp "Animation.setPlaybackRate"
         (doto (com.google.gson.JsonObject.)
           (.addProperty "playbackRate" ^Number (double rate))))
  (when (== 1 rate)
    (.send cdp "Animation.disable")))

(defn- reload-page!
  "Reloads the page as `settings/refresh-test-env!` does, waiting as long as
  a busy machine takes for it."
  []
  (let [page (w/get-page)]
    (.reload page (doto (com.microsoft.playwright.Page$ReloadOptions.) (.setTimeout 60000.0)))
    (.waitFor (.first (w/get-by-test-id "page title"))
              (doto (com.microsoft.playwright.Locator$WaitForOptions.) (.setTimeout 60000.0)))
    (settings/wait-test-env-ready!)))

(defn- add-date-property-to-ghost!
  "Adds `property` as a Date property, waits for its still copy to leave the
  page and returns how it faded (`ghost-fade-js`)."
  [property stall?]
  (w/eval-js ghost-fade-probe-js stall?)
  (bring-add-button-into-view!)
  (w/click add-button)
  (w/wait-for combobox-input)
  (util/wait-timeout 700)
  (util/press-seq property {:delay 20})
  (w/click (str popup " .menu-link:has-text('New option')"))
  (w/wait-for ".ls-property-type-options [role=option]")
  (util/wait-timeout 1500)
  (let [n (w/eval-js "() => window.__e2eGhosts.length")]
    (w/click ".ls-property-type-options .ls-property-type-option-name:text-is('Date')")
    (w/wait-for (str dialog " .property-pair:has-text('" property "')"))
    ;; Its own still copy has left the page, as the probe saw it, however
    ;; long the page took: the probe times it.
    (wait-for-js "(n) => { const w = window.__e2eGhosts[n]; return !!w && w.removedAt != null; }" n 30000)
    ;; A late second removal would show here
    (util/wait-timeout 300)
    (w/eval-js ghost-fade-js n)))

(deftest add-property-still-copy-goes-when-its-fade-ends-at-1596x918
  (testing "the still copy leaves the page when its fade ends, at whatever rate animations run, at once with no fade, and by itself should the fade never end"
    (with-viewport
      1596 918
      (fn []
        (let [sfx "Qz"
              page (w/get-page)
              cdp (.newCDPSession (.context page) page)]
          (try
            (setup! sfx)
            (testing "animations at 0.2x, as the video recorder runs them"
              (set-animation-rate! cdp 0.2)
              (let [{:strs [leaving removed removes ms lastOpacity fadeFrames errors] :as fade}
                    (add-date-property-to-ghost! (str "Start date " sfx) false)]
                (set-animation-rate! cdp 1)
                (is (and leaving removed) (str "the still copy faded and left, " (pr-str fade)))
                (is (and lastOpacity (<= lastOpacity 0.02))
                    (str "the last frame shows it faded out, not at " (pr-str lastOpacity) " opacity, " (pr-str fade)))
                (is (>= fadeFrames 10) (str "it faded over frames, at 0.2x, " (pr-str fade)))
                (is (and ms (< ms add-property-morph-ghost-linger-ms))
                    (str "it was gone within the safety timeout, after " (pr-str ms) "ms"))
                (is (= 1 removes) "it left once")
                (is (empty? errors) (str "no error, " (pr-str errors)))))
            (testing "a fade that never ends"
              (let [{:strs [removed removes ms errors] :as fade}
                    (add-date-property-to-ghost! (str "End date " sfx) true)]
                (is removed (str "the still copy left all the same, " (pr-str fade)))
                (is (and ms (<= (- add-property-morph-ghost-linger-ms 100) ms (+ add-property-morph-ghost-linger-ms 1000)))
                    (str "at the safety timeout, after " (pr-str ms) "ms"))
                (is (= 1 removes) "it left once")
                (is (empty? errors) (str "no error, " (pr-str errors)))))
            (testing "reduced motion"
              (with-reduced-motion
                (fn []
                  (let [{:strs [removed ms errors] :as fade}
                        (add-date-property-to-ghost! (str "Due date " sfx) false)]
                    (is removed (str "the still copy left, " (pr-str fade)))
                    (is (and ms (< ms 50)) (str "at once, with no fade to wait for, after " (pr-str ms) "ms"))
                    (is (empty? errors) (str "no error, " (pr-str errors)))))))
            (k/esc)
            (w/wait-for-not-visible dialog)
            (finally
              (try
                (set-animation-rate! cdp 1)
                (.detach cdp)
                (finally
                  ;; A new timeline, and no probe, for the tests after this
                  ;; one, should the test have thrown or not
                  (reload-page!))))))))))

(deftest add-property-closed-while-it-is-created-at-1440x900
  (testing "Esc, or Cmd K closing, while a tag's new property is still being created: it joins the tag once created, none is left off it"
    (with-viewport
      1440 900
      (fn []
        (let [sfx "Cx"
              tag (str "Intern" sfx)
              person (setup! sfx)
              date (str "Start date " sfx)
              mentor (str "Mentor " sfx)
              left-off #(apply disj (properties-titled sfx)
                               (concat (tag-properties tag) (tag-properties person)))]
          (exit-while-created! date "Date" k/esc)
          (is (= #{date} (tag-properties tag))
              "Esc: the Date property is on the tag")
          (is (empty? (left-off)) "Esc: no property left off the tag")
          ;; Esc twice: the toolbar, then Cmd K
          (exit-while-created! mentor "Node" #(do (k/esc) (util/wait-timeout 100) (k/esc)))
          (w/wait-for-not-visible dialog)
          (is (= #{date mentor} (tag-properties tag))
              "Cmd K closing: the Node property is on the tag, unfiltered")
          (is (empty? (left-off)) "Cmd K closing: no property left off the tag"))))))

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
          (let [scroll (get (flow) "scroll")]
            (k/esc)
            (w/wait-for-not-visible combobox-input)
            (util/wait-timeout 300)
            (is (= scroll (get (flow) "scroll")) "Esc leaves the body where it was"))
          (assert/assert-is-visible dialog)
          (is (true? (w/eval-js (str "() => document.activeElement === document.querySelector(\"" add-button "\")")))
              "Esc returns the focus to + Add property")
          (is (= "false" (w/eval-js (str "() => document.querySelector(\"" add-button "\").getAttribute('aria-expanded')"))))
          (k/esc)
          (w/wait-for-not-visible dialog))))))
