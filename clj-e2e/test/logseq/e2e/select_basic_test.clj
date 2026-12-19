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
            [wally.main :as w]))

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
  (w/wait-for (loc/filter rows :has-text "New option"))
  (util/wait-timeout 300))

(def ^:private start-sampler-js
  "Samples the picker's list on every frame (rAF) and on every DOM
  mutation: its rows and which of them are highlighted."
  "() => {
     const text = (a) => a.innerText.trim().replace(/\\s+/g, ' ');
     const samples = [];
     const take = (source) => {
       const list = document.querySelector('.cp__select-results');
       if (!list) { samples.push({source, gone: true}); return; }
       const rows = [...list.querySelectorAll('a.menu-link')];
       samples.push({source,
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

(defn- wait-settled!
  "Until the picker shows its cleared query and `item` on top, highlighted."
  [item]
  (.waitForFunction (w/get-page)
                    "(item) => {
                       const first = document.querySelector('.cp__select-results a.menu-link');
                       return document.querySelector('.cp__select-input').value === ''
                         && first && first.innerText.trim() === item
                         && first.classList.contains('chosen');
                     }"
                    item)
  ;; trailing frames
  (util/wait-timeout 300))

(defn- changed-under-the-pick
  "The samples showing the list other than filtered as it was at the pick:
  cleared, re-sorted."
  [samples]
  (let [filtered (:rows (first samples))]
    (remove #(or (:gone %) (= filtered (:rows %))) samples)))

(defn- assert-only-highlighted
  "Every sample of the list changed under the pick highlights `allowed`."
  [samples allowed]
  (let [changed (changed-under-the-pick samples)
        wrong (remove #(contains? allowed (vec (:highlighted %))) changed)]
    (is (seq changed) "the list was sampled after the pick changed it")
    (is (empty? wrong)
        (str (count wrong) " of " (count changed) " samples highlight another row, e.g. "
             (pr-str (map #(select-keys % [:source :highlighted :rows]) (take 3 wrong)))))))

(defn- pick-and-sample!
  "Pick with `pick!` while sampling; the samples until the list settles
  with `item` on top."
  [pick! item]
  (w/eval-js start-sampler-js)
  (pick!)
  (wait-settled! item)
  (stop-sampler!))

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
