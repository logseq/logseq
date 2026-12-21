(ns logseq.e2e.select-pick-basic-test
  "The shared select (`frontend.components.select`) with no query typed: a
  pick shows from the first frame after it as it is once saved, and stays
  so. The picked row is checked (multi), sorted first, highlighted and in
  view; the old value is no longer checked or first. Sampled frame by frame
  (rAF) from the pick until the save has landed, for click and ↵, multi (a
  tag's Extends) and single (a node property of one value)."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest testing is use-fixtures]]
            [jsonista.core :as json]
            [logseq.e2e.api :refer [ls-api-call!]]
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

(def ^:private rows ".cp__select-results a.menu-link")

(defn- suffix [] (string/join (take 6 (str (random-uuid)))))

(def ^:private start-sampler-js
  "Samples the select's list on every frame (rAF): its first rows, which
  are checked and highlighted, where the row `picked` is and whether all of
  it shows, in its list and the window, and which row the ARIA names (the
  input, while it has focus).
  Frames after the pick, a click or ↵, are marked `after`."
  "(picked) => {
     const text = (a) => a.innerText.trim().replace(/\\s+/g, ' ');
     const frames = [];
     let after = false;
     const mark = (e) => { if (e.type === 'click' || e.key === 'Enter') after = true; };
     window.addEventListener('click', mark, true);
     window.addEventListener('keydown', mark, true);
     const take = () => {
       const list = document.querySelector('.cp__select-results');
       if (!list) { frames.push({after, gone: true}); return; }
       const scroller = list.closest('.item-results-wrap');
       const rows = [...list.querySelectorAll('a.menu-link')];
       // as drawn: the row's check indicator
       const checked = (a) => !!a.querySelector('[data-state=checked]');
       const row = rows.find((a) => text(a) === picked);
       const inView = (() => {
         if (!row) return false;
         const r = row.getBoundingClientRect(), s = scroller.getBoundingClientRect();
         return r.top >= s.top - 1 && r.bottom <= s.bottom + 1 && r.top >= 0 && r.bottom <= window.innerHeight;
       })();
       const input = document.querySelector('.cp__select-input');
       const active = input?.getAttribute('aria-activedescendant');
       frames.push({after,
                    rows: rows.slice(0, 3).map(text),
                    checked: rows.filter(checked).map(text),
                    highlighted: rows.filter((a) => a.classList.contains('chosen')).map(text),
                    pickedIdx: row ? rows.indexOf(row) : -1,
                    pickedInView: inView,
                    ariaSelected: rows.filter((a) => a.getAttribute('aria-selected') === 'true').map(text),
                    inputFocused: !!input && document.activeElement === input,
                    activeDescendant: active ? (document.getElementById(active) ? text(document.getElementById(active)) : null) : null});
     };
     let sampling = true;
     const frame = () => { if (sampling) { take(); requestAnimationFrame(frame); } };
     requestAnimationFrame(frame);
     window.__stopPickSampler = () => {
       sampling = false;
       window.removeEventListener('click', mark, true);
       window.removeEventListener('keydown', mark, true);
       return JSON.stringify(frames);
     };
   }")

(defn- start-sampler!
  [picked]
  (.evaluate (w/get-page) start-sampler-js picked))

(defn- first-row
  []
  (w/eval-js "() => document.querySelector('.cp__select-results a.menu-link').innerText.trim()"))

(defn- stop-sampler!
  []
  (json/read-value (w/eval-js "() => window.__stopPickSampler()")
                   json/keyword-keys-object-mapper))

(defn- frames-str
  [frames]
  (pr-str (map #(select-keys % [:gone :rows :checked :highlighted :pickedIdx :pickedInView]) frames)))

(defn- wrong-frame
  "What's wrong with a frame after the pick, or nil. `multi?`: the picked row
  must be checked and the old value not."
  [{:keys [gone checked highlighted pickedIdx pickedInView ariaSelected inputFocused activeDescendant] :as frame} picked old multi?]
  (cond
    gone nil
    (not= 0 pickedIdx) (str picked " isn't the first row")
    (= old (first (:rows frame))) (str old ", the old value, is the first row")
    (not pickedInView) (str picked " isn't in view")
    (not= [picked] highlighted) (str picked " isn't the highlighted row")
    (and multi? (not (some #{picked} checked))) (str picked " isn't checked")
    (and multi? (some #{old} checked)) (str old ", the old value, is checked")
    (not= [picked] ariaSelected) (str picked " isn't the aria-selected row")
    (and inputFocused (not= picked activeDescendant)) (str "aria-activedescendant doesn't name " picked)
    (and (not inputFocused) activeDescendant) "the input names a row while it hasn't focus"))

(defn- assert-every-frame-after-the-pick
  [frames picked old multi?]
  (let [after (drop-while (complement :after) frames)
        listed (remove :gone after)
        wrong (keep-indexed (fn [i frame]
                              (when-let [why (wrong-frame frame picked old multi?)]
                                [i why frame]))
                            after)]
    (is (< 10 (count after)) (str "frames were sampled after the pick: " (count after)))
    (is (seq listed) "the list was sampled after the pick")
    (is (empty? wrong)
        (str (count wrong) " of " (count after) " frames after the pick are wrong, from frame "
             (ffirst wrong) ": " (string/join "; " (distinct (map second wrong)))
             ". First wrong frames: " (frames-str (map last (take 3 wrong)))))))

(defn- highlight-by-keys!
  "↓ through the list until the row `item` is the highlighted one."
  [item]
  (loop [n 0]
    (when-not (w/visible? (loc/filter (str rows ".chosen") :has-text item))
      (when (< n 80)
        (k/arrow-down)
        (util/wait-timeout 30)
        (recur (inc n)))))
  (w/wait-for (loc/filter (str rows ".chosen") :has-text item)))

(defn- pick!
  "Picks the row `item`: clicks it, the pointer coming to it first; or
  highlights it with ↓ and presses ↵."
  [how item]
  (let [row (loc/filter rows :has-text item)]
    (case how
      :click (do (.scrollIntoViewIfNeeded row)
                 (.hover row)
                 (util/wait-timeout 200)
                 (start-sampler! item)
                 (w/click row))
      :enter (do (highlight-by-keys! item)
                 (util/wait-timeout 200)
                 (start-sampler! item)
                 (k/enter)))))

;; ---------------------------------------------------------------------------
;; Multi: a new tag's Extends, Root Tag as saved, Person far down the list
;; ---------------------------------------------------------------------------

(defn- open-extends-picker!
  "A new tag, more tags listed before Person than the picker shows, and the
  tag's Extends picker open on Root Tag, no query typed."
  []
  (let [s (suffix)
        tag-name (str "pick-tag-" s)]
    (w/eval-js (str "async () => {
                       for (let i = 0; i < 30; i++)
                         await logseq.api.create_tag('Bulk Pick ' + String(i).padStart(2, '0') + ' " s "');
                     }"))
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

(defn- pick-extends-and-sample!
  [how]
  (open-extends-picker!)
  (is (= "Root Tag" (first-row)) "Root Tag, as saved, is first")
  (pick! how "Person")
  ;; saved: the tag extends Person
  (w/wait-for (loc/filter ".property-value" :has-text "Person"))
  (util/wait-timeout 500)
  (let [frames (stop-sampler!)]
    (assert-every-frame-after-the-pick frames "Person" "Root Tag" true)
    (testing "the picker stays open"
      (is (w/visible? ".cp__select-input"))))
  (k/esc))

(deftest multi-click-shows-the-pick-from-the-next-frame
  (testing "clicking Person in a new tag's Extends: checked, first, in view, Root Tag not checked, from the next frame on"
    (pick-extends-and-sample! :click)))

(deftest multi-enter-shows-the-pick-from-the-next-frame
  (testing "↓ to Person, ↵ in a new tag's Extends: checked, first, in view, Root Tag not checked, from the next frame on"
    (pick-extends-and-sample! :enter)))

;; ---------------------------------------------------------------------------
;; Single: a node property of one value, Grace as saved, more people listed
;; than the picker shows
;; ---------------------------------------------------------------------------

(defn- open-single-picker!
  "A node property of one value, set to Grace on a new page, its picker open
  on it, no query typed; the people it lists are each another page's value.
  The person names, by first name."
  []
  (let [s (suffix)
        property (str "mentor-" s)
        page-name (str "pick-intern-" s)
        people (into ["Ada" "Grace" "Linus" "Margaret" "Ken" "Barbara"]
                     (map #(str "Bulk " (format "%02d" %)) (range 16)))
        title #(str % " " s)]
    (w/eval-js (str "async () => {
                       const s = '" s "';
                       await logseq.api.upsert_property('" property "', {type: 'node', cardinality: 'one'});
                       const ids = {};
                       for (const n of " (json/write-value-as-string people) ") {
                         const person = await logseq.api.create_page(n + ' ' + s, null, {redirect: false});
                         ids[n] = person.id;
                         const holder = await logseq.api.create_page('pick-holder-' + n + '-' + s, null, {redirect: false});
                         await logseq.api.upsert_block_property(holder.uuid, '" property "', person.id);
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
    title))

(defn- pick-single-and-sample!
  [how]
  (let [title (open-single-picker!)
        picked (title "Linus")
        old (title "Grace")]
    (is (= old (first-row)) "Grace, as saved, is first")
    (pick! how picked)
    ;; saved, and the picker closed
    (w/wait-for (loc/filter ".property-value" :has-text picked))
    (w/wait-for-not-visible ".cp__select-results")
    (util/wait-timeout 300)
    (let [frames (stop-sampler!)]
      (assert-every-frame-after-the-pick frames picked old false)
      (is (:gone (last frames)) "the picker closed"))))

(deftest single-click-shows-the-pick-from-the-next-frame
  (testing "clicking Linus for a one-value node property: first, highlighted, in view, from the next frame until it closes"
    (pick-single-and-sample! :click)))

(deftest single-enter-shows-the-pick-from-the-next-frame
  (testing "↓ to Linus, ↵ for a one-value node property: first, highlighted, in view, from the next frame until it closes"
    (pick-single-and-sample! :enter)))
