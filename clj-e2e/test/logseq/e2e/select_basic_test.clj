(ns logseq.e2e.select-basic-test
  "The shared select (`frontend.components.select`), as the Extends picker
  of a tag's config: what its list shows while a pick changes it, frame by
  frame. The pick clears the query at once; the write re-sorts the list
  frames later."
  (:require [clojure.string :as string]
            [clojure.test :refer [deftest testing is use-fixtures]]
            [jsonista.core :as json]
            [logseq.e2e.api :refer [ls-api-call!]]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
            [logseq.e2e.page :as page]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import (com.microsoft.playwright Page$WaitForFunctionOptions TimeoutError)))

(use-fixtures :once fixtures/open-page)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph)

(def ^:private rows ".cp__select-results a.menu-link")

(defn- open-extends-picker!
  "Tag `tag-name`, made through the plugin API: its page, its tag config
  unfolded (folded at first, by the arrow left of the title) and the
  Extends picker open, listing `parent`."
  [tag-name parent]
  (ls-api-call! :editor.createTag parent)
  (ls-api-call! :editor.createTag tag-name)
  (page/goto-page tag-name)
  (w/wait-for "div[data-testid='page title']")
  (util/wait-timeout 300)
  (let [extends-value (loc/filter ".property-value" :has-text "Root Tag")]
    (when-not (w/visible? extends-value)
      (.hover (w/-query "div[data-testid='page title']"))
      (w/click "div[data-testid='page title'] a.block-control"))
    (w/click extends-value))
  (w/wait-for (loc/filter rows :has-text parent)))

(defn- filter-by!
  "Type `query` into the picker and wait for the list it filters to."
  [query]
  (util/press-seq query {:delay 20})
  (.waitForFunction (w/get-page)
                    "(query) => document.querySelector('.cp__select-input').value === query"
                    query)
  ;; the query reaches the list a debounce later
  (util/wait-timeout 400))

(defn- highlighted
  "The texts of the picker's highlighted rows."
  []
  (vec (w/eval-js "() => [...document.querySelectorAll('.cp__select-results a.menu-link.chosen')]
                     .map((a) => a.innerText.trim())")))

(def ^:private start-sampler-js
  "Samples the picker's list on every frame (rAF) and on every DOM
  mutation: its rows, which of them are highlighted, and when (ms)."
  "() => {
     const text = (a) => a.innerText.trim().replace(/\\s+/g, ' ');
     const samples = [];
     const t0 = performance.now();
     const take = (source) => {
       const t = Math.round(performance.now() - t0);
       const list = document.querySelector('.cp__select-results');
       if (!list) { samples.push({source, t, gone: true}); return; }
       const rows = [...list.querySelectorAll('a.menu-link')];
       samples.push({source, t,
                     rows: rows.map(text),
                     highlighted: rows.filter((a) => a.classList.contains('chosen')).map(text)});
     };
     const observer = new MutationObserver(() => take('mutation'));
     observer.observe(document.body, {subtree: true, childList: true, attributes: true, characterData: true});
     let sampling = true;
     const frame = () => { if (sampling) { take('frame'); requestAnimationFrame(frame); } };
     take('start');
     requestAnimationFrame(frame);
     window.__stopSelectSampler = () => {
       sampling = false;
       observer.disconnect();
       return JSON.stringify(samples);
     };
   }")

(defn- stop-sampler!
  []
  (json/read-value (w/eval-js "() => window.__stopSelectSampler()")
                   json/keyword-keys-object-mapper))

(defn- wait-highlighted?
  "Whether, within `timeout` ms, the picker shows its cleared query with the
  row reading `item` highlighted."
  [item timeout]
  (try
    (.waitForFunction (w/get-page)
                      "(item) => {
                         const chosen = document.querySelector('.cp__select-results a.menu-link.chosen');
                         return document.querySelector('.cp__select-input').value === ''
                           && chosen && chosen.innerText.trim() === item;
                       }"
                      item
                      (.setTimeout (Page$WaitForFunctionOptions.) (double timeout)))
    ;; trailing frames
    (util/wait-timeout 300)
    true
    (catch TimeoutError _e false)))

(defn- changed-under-the-pick
  "The samples showing the list other than filtered as it was at the pick:
  cleared, re-sorted."
  [samples]
  (let [filtered (:rows (first samples))]
    (remove #(or (:gone %) (= filtered (:rows %))) samples)))

(defn- sample-str
  [samples]
  (pr-str (map #(-> (select-keys % [:source :t :highlighted :rows])
                    (update :rows (partial take 4)))
               samples)))

(defn- assert-only-highlighted
  "Every sample of the list changed under the pick highlights `allowed`."
  [samples allowed]
  (let [changed (changed-under-the-pick samples)
        wrong (remove #(contains? allowed (vec (:highlighted %))) changed)]
    (is (seq changed) "the list was sampled after the pick changed it")
    (is (empty? wrong)
        (str (count wrong) " of " (count changed) " samples highlight another row, e.g. "
             (sample-str (take 3 wrong))))))

(defn- pick-and-sample!
  "Pick with `pick!` while sampling; the samples until the list settles
  with `item` highlighted."
  [pick! item]
  (w/eval-js start-sampler-js)
  (pick!)
  (let [settled? (wait-highlighted? item 5000)
        samples (stop-sampler!)]
    (is settled? (str item " is highlighted once the pick is saved; last samples: "
                      (sample-str (take-last 3 samples))))
    samples))

(defn- pick-by-enter!
  "Filter by `query`, ↵ its highlighted row `item`, until the list settles."
  [query item]
  (filter-by! query)
  (is (= [item] (highlighted)))
  (k/enter)
  (is (wait-highlighted? item 5000)))

(deftest click-keeps-the-pick-highlighted
  (testing "clicking Person in the filtered Extends picker: no frame highlights another row of the cleared list"
    (open-extends-picker! "select-click-tag" "Person")
    (filter-by! "Pers")
    (let [person (loc/filter rows :has-text "Person" :has-not-text "New option")]
      ;; a pointer comes to the row first
      (.hover person)
      (let [samples (pick-and-sample! #(w/click person) "Person")]
        (assert-only-highlighted samples #{["Person"]})))
    (testing "the picker stays open (several parents)"
      (is (w/visible? ".cp__select-input")))
    (k/esc)))

(deftest enter-keeps-the-pick-highlighted
  (testing "↵ on Person in the filtered Extends picker: no frame highlights another row of the cleared list"
    (open-extends-picker! "select-enter-tag" "Person")
    (filter-by! "Pers")
    (w/wait-for (loc/filter (str rows ".chosen") :has-text "Person"))
    (let [samples (pick-and-sample! k/enter "Person")]
      (assert-only-highlighted samples #{["Person"]}))
    (k/esc)))

(deftest new-option-highlights-no-other-row
  (testing "picking New option: no row is highlighted until the new tag is listed, then it is"
    (open-extends-picker! "select-new-option-tag" "Person")
    (let [new-tag (str "Pers" (string/join (take 6 (str (random-uuid)))))]
      (util/press-seq new-tag {:delay 20})
      (let [new-option (loc/filter rows :has-text "New option")]
        (w/wait-for new-option)
        (.hover new-option)
        (let [samples (pick-and-sample! #(w/click new-option) new-tag)]
          (assert-only-highlighted samples #{[] [new-tag]}))))
    (k/esc)))

(deftest new-option-is-found-by-the-tag-it-makes
  (testing "New option “SelectTrim ” (a trailing space) makes SelectTrim: that row gets the highlight"
    (open-extends-picker! "select-trim-tag" "Person")
    ;; Person first: the new tag lists second, so falling back to the
    ;; first row doesn't pass for finding it
    (pick-by-enter! "Pers" "Person")
    (util/press-seq "SelectTrim " {:delay 20})
    (let [new-option (loc/filter rows :has-text "New option")]
      (w/wait-for new-option)
      (.hover new-option)
      (let [samples (pick-and-sample! #(w/click new-option) "SelectTrim")]
        (assert-only-highlighted samples #{[] ["SelectTrim"]})))
    (k/esc)))

(deftest a-new-query-after-a-pick-highlights-its-first-row
  (testing "↵ unchecks Person, which sorts down; filtered to Card next, Card is highlighted and ↵ picks it"
    (ls-api-call! :editor.createTag "Animal")
    (open-extends-picker! "select-requery-tag" "Person")
    (pick-by-enter! "Pers" "Person")
    (pick-by-enter! "Anim" "Animal")
    (pick-by-enter! "Pers" "Person")
    (filter-by! "Card")
    (is (= ["Card"] (highlighted)))
    (k/enter)
    (w/wait-for (loc/filter ".property-value" :has-text "Card"))
    (k/esc)))

(deftest closing-the-picker-ends-the-pick
  (testing "reopened after a pick, the picker highlights its first row, not the pick"
    (open-extends-picker! "select-reopen-tag" "Person")
    (pick-by-enter! "Pers" "Person")
    ;; Person, Task: the pick lists second
    (pick-by-enter! "Task" "Task")
    (k/esc)
    (w/wait-for-not-visible ".cp__select-input")
    (w/click (.first (loc/filter ".property-value" :has-text "Person")))
    (w/wait-for (loc/filter rows :has-text "Task"))
    (util/wait-timeout 300)
    (is (= ["Person"] (highlighted)))
    (k/esc)))

(defn- make-tags-past-the-shown-rows!
  "110 tags listed after Person and Task, then `parents`, so a cleared
  picker (100 rows) shows Person and Task but not `parents`."
  [& parents]
  (w/eval-js (str "async () => {
                     for (let i = 0; i < 110; i++)
                       await logseq.api.create_tag('ZSelectBulk' + String(i).padStart(3, '0'));
                     for (const parent of " (json/write-value-as-string parents) ")
                       await logseq.api.create_tag(parent);
                   }")))

(deftest a-pick-past-the-shown-rows-highlights-no-other-row
  (make-tags-past-the-shown-rows! "ZZSelectParent")
  (open-extends-picker! "select-limit-tag" "Person")
  ;; Person first, so unchecking the other parent leaves the picker open
  (pick-by-enter! "Pers" "Person")
  (testing "picking a tag the cleared list doesn't show: no row until it's listed, then it"
    (filter-by! "ZZSel")
    (let [parent (loc/filter rows :has-text "ZZSelectParent" :has-not-text "New option")]
      (.hover parent)
      (let [samples (pick-and-sample! #(w/click parent) "ZZSelectParent")]
        (assert-only-highlighted samples #{[] ["ZZSelectParent"]}))))
  (testing "unchecked and saved, it's no longer listed: the pick lets go of the first row, only then"
    (filter-by! "ZZSel")
    (w/eval-js start-sampler-js)
    (k/enter)
    (let [settled? (wait-highlighted? "Person" 6000)
          samples (stop-sampler!)
          early (filter #(and (= ["Person"] (:highlighted %))
                              (some #{"ZZSelectParent"} (:rows %)))
                        samples)]
      (is settled? (str "the first row is highlighted again; last samples: " (sample-str (take-last 3 samples))))
      (assert-only-highlighted samples #{["ZZSelectParent"] [] ["Person"]})
      (is (empty? early)
          (str "Person is highlighted while ZZSelectParent is still listed, e.g. " (sample-str (take 2 early))))))
  (k/esc))

(def ^:private slow-save-ms 3000)

(def ^:private slow-saves-js
  "Delays every save, the db worker's apply-outliner-ops, by `slow-save-ms`;
  the caller's promise still settles once it's done. `window.__fastSaves()`
  undoes it."
  (str "() => {
          const send = Worker.prototype.postMessage;
          Worker.prototype.postMessage = function (message, ...rest) {
            let save = false;
            try {
              save = JSON.stringify(message?.argumentList ?? null).includes('thread-api/apply-outliner-ops');
            } catch (_e) {}
            if (save) setTimeout(() => send.call(this, message, ...rest), " slow-save-ms ");
            else send.call(this, message, ...rest);
          };
          window.__fastSaves = () => { Worker.prototype.postMessage = send; };
        }"))

(defn- assert-waits-for-the-slow-save
  "Over `samples`, the cleared list highlights no row until `item` is
  listed, for as long as the save takes, then `item`."
  [samples item]
  (assert-only-highlighted samples #{[] [item]})
  (let [waiting (filter #(and (not (:gone %)) (= [] (:highlighted %)))
                        (changed-under-the-pick samples))]
    (is (<= (- slow-save-ms 300) (- (:t (last waiting) 0) (:t (first waiting) 0)))
        (str "no row is highlighted for the save's " slow-save-ms " ms, past any timeout; waited "
             (- (:t (last waiting) 0) (:t (first waiting) 0)) " ms"))))

(deftest a-slow-save-highlights-no-other-row
  (testing (str "saves " slow-save-ms " ms late: a pick past the shown rows leaves no row highlighted until it's listed")
    (make-tags-past-the-shown-rows! "ZZSelectSlowA" "ZZSelectSlowB")
    (open-extends-picker! "select-slow-tag" "Person")
    (pick-by-enter! "Pers" "Person")
    (w/eval-js slow-saves-js)
    (try
      (testing "click"
        (filter-by! "ZZSelectSlowA")
        (let [parent (loc/filter rows :has-text "ZZSelectSlowA")]
          (.hover parent)
          (w/eval-js start-sampler-js)
          (w/click parent)
          (let [settled? (wait-highlighted? "ZZSelectSlowA" (+ slow-save-ms 6000))
                samples (stop-sampler!)]
            (is settled? (str "ZZSelectSlowA is highlighted once saved; last samples: " (sample-str (take-last 3 samples))))
            (assert-waits-for-the-slow-save samples "ZZSelectSlowA"))))
      (testing "↵"
        (filter-by! "ZZSelectSlowB")
        (is (= ["ZZSelectSlowB"] (highlighted)))
        (w/eval-js start-sampler-js)
        (k/enter)
        (let [settled? (wait-highlighted? "ZZSelectSlowB" (+ slow-save-ms 6000))
              samples (stop-sampler!)]
          (is settled? (str "ZZSelectSlowB is highlighted once saved; last samples: " (sample-str (take-last 3 samples))))
          (assert-waits-for-the-slow-save samples "ZZSelectSlowB")))
      (finally
        (w/eval-js "() => window.__fastSaves && window.__fastSaves()")))
    (k/esc)))

(deftest overlapping-saves-highlight-only-the-new-option
  (testing (str "saves " slow-save-ms " ms late: New option picked while an earlier pick saves; only the new tag gets the highlight")
    (ls-api-call! :editor.createTag "ZZSelectOverlap")
    (open-extends-picker! "select-overlap-tag" "Person")
    (w/eval-js slow-saves-js)
    (try
      (filter-by! "ZZSelectOverlap")
      (is (= ["ZZSelectOverlap"] (highlighted)))
      (k/enter)
      (let [new-tag (str "SelectOverlapNew" (string/join (take 6 (str (random-uuid)))))]
        ;; ZZSelectOverlap's save lands after this pick
        (util/press-seq new-tag {:delay 20})
        (let [new-option (loc/filter rows :has-text "New option")]
          (w/wait-for new-option)
          (.hover new-option)
          (w/eval-js start-sampler-js)
          (w/click new-option)
          (let [settled? (wait-highlighted? new-tag (+ (* 2 slow-save-ms) 8000))
                samples (stop-sampler!)]
            (is settled? (str new-tag " is highlighted once made; last samples: " (sample-str (take-last 3 samples))))
            (is (some #(= "ZZSelectOverlap" (first (:rows %))) (changed-under-the-pick samples))
                "ZZSelectOverlap's save landed (it sorts first, as chosen) while the new tag's was pending")
            (assert-only-highlighted samples #{[] [new-tag]}))))
      (finally
        (w/eval-js "() => window.__fastSaves && window.__fastSaves()")))
    (k/esc)))

(def ^:private fail-next-save-js
  "Answers the next save, the db worker's apply-outliner-ops, with the
  worker's reply for a failed one, so the caller's promise rejects; then
  saves go through again. `window.__fastSaves()` undoes it before that."
  "() => {
     const send = Worker.prototype.postMessage;
     Worker.prototype.postMessage = function (message, ...rest) {
       let save = false;
       try {
         save = JSON.stringify(message?.argumentList ?? null).includes('thread-api/apply-outliner-ops');
       } catch (_e) {}
       if (!save) return send.call(this, message, ...rest);
       Worker.prototype.postMessage = send;
       const data = {id: message.id, type: 'RAW',
                     value: '[\"^ \",\"~:ex-data\",[\"^ \",\"~:select-test\",\"failed\"],\"~:ex-message\",\"The select test fails this save\"]'};
       setTimeout(() => this.dispatchEvent(new MessageEvent('message', {data})), 400);
     };
     window.__fastSaves = () => { Worker.prototype.postMessage = send; };
   }")

(deftest a-failed-save-highlights-the-first-row-again
  (make-tags-past-the-shown-rows! "ZZSelectFail")
  (open-extends-picker! "select-fail-tag" "Person")
  (pick-by-enter! "Pers" "Person")
  (testing "picking a tag the cleared list doesn't show, whose save fails: the first row is highlighted again"
    (w/eval-js fail-next-save-js)
    (try
      (filter-by! "ZZSelectFail")
      (w/eval-js start-sampler-js)
      (k/enter)
      (let [settled? (wait-highlighted? "Person" 5000)
            samples (stop-sampler!)]
        (is settled? (str "Person, the first row, is highlighted once the save fails; last samples: "
                          (sample-str (take-last 3 samples))))
        (assert-only-highlighted samples #{[] ["Person"]}))
      (finally
        (w/eval-js "() => window.__fastSaves && window.__fastSaves()"))))
  (testing "↵ acts on it: unchecks Person, the only parent"
    (k/enter)
    (w/wait-for (loc/filter ".property-value" :has-text "Root Tag"))))
