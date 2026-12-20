(ns frontend.components.select
  "Generic component for fuzzy searching items to select an item. See
  select-config to add a new use or select-type for this component. To use the
  new select-type, create an event that calls `select/dialog-select!` with the
  select-type. See the :graph/open command for a full example."
  (:require [clojure.string :as string]
            [frontend.components.combobox :as combobox]
            [frontend.config :as config]
            [frontend.context.i18n :refer [t]]
            [frontend.handler.common.developer :as dev-common-handler]
            [frontend.handler.repo :as repo-handler]
            [frontend.modules.shortcut.core :as shortcut]
            [frontend.search :as search]
            [frontend.state :as state]
            [frontend.ui :as ui]
            [frontend.util :as util]
            [frontend.util.text :as text-util]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.ui :as shui]
            [reitit.frontend.easy :as rfe]
            [io.factorhouse.hsx.core :as hsx]))

(defn- create-item-renderer-config
  "Create unified item renderer config for select component."
  [multiple-choices? selected-choices extract-value-fn]
  {:multi-select? multiple-choices?
   :selected-choices selected-choices
   :extract-value-fn extract-value-fn
   ;; An item can bring its own icon and variant; `:icon false` for none
   ;; (one in its label).
   :icon-fn (fn [item]
              (let [icon (:icon item)]
                (cond
                  (false? icon) nil
                  (some? icon) icon
                  :else
                  (let [label (if (string? (:label item)) (:label item) "")]
                    (cond
                      (string/starts-with? label "New option:") "plus"
                      (string/starts-with? label "New tag:") "plus"
                      (string/starts-with? label "Convert") "file"
                      :else "property")))))
   :icon-variant-fn (fn [item]
                      (let [label (if (string? (:label item)) (:label item) "")]
                        (cond
                          (:icon-variant item) (:icon-variant item)
                          (or (string/starts-with? label "New option:")
                              (string/starts-with? label "New tag:")) :create
                          :else :default)))
   :new-item-patterns ["New option:" "New tag:" "Convert"]
   :show-breadcrumbs? true
   :breadcrumb-fn (fn [item] (:header item))
   :on-pointer-down util/stop-propagation
   :gap-size 3})

(defn- pin-let-go?
  "Whether a pick no longer listed lets go of the highlight, for the first
  row's: an unchecking, once saved (the promise its on-chosen returned
  settled, or the caller no longer lists the value as chosen). A pick that
  checks an item waits for it however long the save takes: the caller lists
  it only after."
  [{:keys [deselect? settled? was-chosen? value]} selected-choices]
  (boolean
   (and deselect?
        (or settled?
            (and was-chosen?
                 (not (contains? (set selected-choices) value)))))))

(defn- pinned-item-fn
  "Whether an item is the pinned pick's: by its value; for a new option,
  the item the pick makes, by its title, trimmed as making it trims (not
  whatever else gets chosen meanwhile, say by an earlier pick's save)."
  [{:keys [new? value text]} extract-fn extract-chosen-fn exact-transform-fn]
  (if new?
    (let [title #(exact-transform-fn (string/trim (str %)))
          text' (title text)]
      #(= text' (title (extract-fn %))))
    #(= value (extract-chosen-fn %))))

(defn- pick-choices
  "The chosen values a pick makes of `choices`: its value added, or removed
  (unchecked); a single select's, its value alone."
  [choices {:keys [value deselect? single?]}]
  (cond
    single? #{value}
    deselect? (disj choices value)
    :else (conj choices value)))

(defn- live-picks
  "The picks still shown over the caller's chosen values `saved`, in the
  order made: all but the first ones done with. A pick is done with once
  saved (the promise its on-chosen returned resolved, or it returned none)
  and `saved` has it, or has changed since, whatever order the caller's
  update and the promise come in. A later pick waits for the earlier ones."
  [saved picks]
  (drop-while (fn [{:keys [settled? saved-then] :as pick}]
                (and settled?
                     (or (not= saved saved-then)
                         (= saved (pick-choices saved pick)))))
              picks))

(hsx/defc search-input
  [*input {:keys [prompt-key input-default-placeholder input-opts on-input]}]
  (let [[input set-input!] (hooks/use-state @*input)
        *input-el (hooks/use-ref nil)]
    (hooks/use-effect!
     (fn []
       (reset! *input input)
       (when (fn? on-input) (on-input input)))
     [(hooks/use-debounced-value input 100)])

    (hooks/use-effect!
     (fn []
       (when (= "" @*input)
         (set-input! "")))
     [(hooks/use-debounced-value @*input 100)])

    (hooks/use-effect!
     (fn []
       (when-not (util/mobile?)
         (js/setTimeout
          (fn []
            (some-> (hooks/deref *input-el) (.focus)))
          0))
       (fn []))
     [])

    [:div.input-wrap
     [:input.cp__select-input.w-full
      (merge {:type "text"
              :ref *input-el
              :class "!p-1.5"
              :placeholder (or input-default-placeholder (t prompt-key))
              :auto-focus (not (util/mobile?))
              :value input
              :on-change (fn [e]
                           (let [v (util/evalue e)]
                             (set-input! v)))}
             input-opts)]]))

(hsx/defc ^:large-vars/cleanup-todo select
  "Provides a select dropdown powered by a fuzzy search. Takes the following options:
   * :items - Vec of things to select from. Assumes a vec of maps with :value key by default. Required option,
     unless :chosen->items
   * :chosen->items - Fn of the chosen values (a set) to the items, for items that depend on them: sorted
     chosen first, say. Called with the chosen values shown, a pick's from the pick on, before it's saved
   * :selected-choices - The chosen values, as saved
   * :limit - Limit number of items to search. Default is 100
   * :on-chosen - Optional fn to perform an action with chosen item
   * :extract-fn - Fn applied to each item during fuzzy search. Default is :value
   * :extract-chosen-fn - Fn applied to each item when choosing an item. Default is identity
   * :show-new-when-not-exact-match? - Boolean to allow new values be entered. Default is false
   * :exact-match-exclude-items - A set of strings that can't be added as a new item. Default is #{}
   * :transform-fn - Optional fn to transform search results given results and current input
   * :new-case-sensitive? - Boolean to allow new values to be case sensitive
   * :loading? - whether it's loading the items
   TODO: Describe more options"
  [{:keys [items chosen->items limit on-chosen empty-placeholder grouped?
           prompt-key input-default-placeholder close-modal?
           extract-fn extract-chosen-fn host-opts on-input input-opts
           item-cp transform-fn tap-*input-val
           multiple-choices? on-apply new-case-sensitive?
           dropdown? show-new-when-not-exact-match? exact-match-exclude-items
           input-container initial-open? loading?
           choose-first-on-enter?
           clear-input-on-chosen?]
    :or {limit 100
         prompt-key :select/default-prompt
         empty-placeholder (fn [_t] [:div])
         close-modal? true
         extract-fn :value
         extract-chosen-fn identity
         exact-match-exclude-items #{}
         initial-open? true
         clear-input-on-chosen? true}
    :as opts}]
  (shortcut/use-disable-all-shortcuts!)
  (let [*input (hooks/use-memo #(atom "") [])
        *toggle (hooks/use-memo #(atom nil) [])
        listbox-id (hooks/use-memo #(str "ls-select-" (random-uuid)) [])
        ;; the picks not yet saved, shown at once (see choose-result!)
        *picks (hooks/use-memo #(atom []) [])
        ;; the last pick, kept the highlighted row (see choose-result!)
        *pinned (hooks/use-memo #(atom nil) [])
        [input] (hooks/use-atom *input)
        [picks] (hooks/use-atom *picks)
        [pinned] (hooks/use-atom *pinned)
        saved-choices (set (:selected-choices opts))
        ;; the latest, for a pick's save resolving
        *saved-choices (hooks/use-ref saved-choices)
        _ (hooks/set-ref! *saved-choices saved-choices)
        live-picks' (live-picks saved-choices picks)
        ;; what's shown chosen: the saved values and the picks made since
        selected-choices (reduce pick-choices saved-choices live-picks')
        _ (hooks/use-effect!
           (fn []
             (when (not= (count live-picks') (count picks))
               (swap! *picks #(vec (live-picks saved-choices %)))))
           [saved-choices picks])
        _ (hooks/use-effect!
           (fn []
             ;; a query typed after the pick ends it
             (add-watch *input ::unpin (fn [_ _ old new]
                                         (when (not= old new)
                                           (reset! *pinned nil))))
             #(remove-watch *input ::unpin))
           [])
        _ (hooks/use-effect!
           (fn []
             #(shui/dialog-close! :ls-select-modal))
           [])
        _ (hooks/use-effect!
           (fn []
             (when (fn? tap-*input-val)
               (tap-*input-val *input)))
           [tap-*input-val *input])
        choices-of (fn [chosen]
                     (cond->>
                      (remove nil? (if chosen->items (chosen->items chosen) items))
                       (seq input)
                       (remove :clear?)))
        found (fn [choices n]
                (->>
                 (cond-> (search/fuzzy-search choices input :limit n :extract-fn extract-fn)
                   (fn? transform-fn)
                   (transform-fn input))
                 (remove nil?)))
        ;; the items as a pick not yet saved makes them
        picked-items? (and chosen->items (not= selected-choices saved-choices))
        saved-full-choices (choices-of saved-choices)
        full-choices (if picked-items?
                       (choices-of selected-choices)
                       saved-full-choices)
        search-result' (if picked-items?
                         ;; A pick not yet saved shows what it does to the
                         ;; rows listed: their order, the rows it hides. It
                         ;; lists no row the saved values don't: one past
                         ;; the shown rows waits for the save.
                         (let [listed (set (map extract-chosen-fn (found saved-full-choices limit)))]
                           (->> (found full-choices (count full-choices))
                                (filter #(contains? listed (extract-chosen-fn %)))
                                (take limit)))
                         (found full-choices limit))
        exact-transform-fn (if new-case-sensitive? identity string/lower-case)
        exact-match? (contains? (set (map (comp exact-transform-fn str extract-fn) search-result'))
                                (exact-transform-fn input))
        search-result' (if (and multiple-choices? (not (string/blank? input)))
                         (sort-by (fn [item]
                                    (not (contains? selected-choices (:value item))))
                                  search-result')
                         search-result')
        new-option {:value input
                    :label (t :select/new-option input)}
        search-result (if (and show-new-when-not-exact-match?
                               (not exact-match?)
                               (not (string/blank? input))
                               (not (exact-match-exclude-items input)))
                        (let [current-input (exact-transform-fn input)
                              matches? (some (fn [item]
                                               (and (string? item)
                                                    (string? current-input)
                                                    (string/includes?
                                                     (string/lower-case item)
                                                     (string/lower-case current-input))))
                                             (set (map (comp exact-transform-fn str extract-fn) search-result')))]
                          (->>
                           (if matches?
                             (cons
                              (first search-result')
                              (cons
                               new-option
                               (rest search-result')))
                             (cons new-option search-result'))
                           (remove nil?)))
                        search-result')
        pin-item? (when pinned
                    (pinned-item-fn pinned extract-fn extract-chosen-fn exact-transform-fn))
        pin-listed? (boolean (and pinned (some pin-item? search-result)))
        ;; Listed, or to be: past the shown rows, or being made. Picked
        ;; from a list the caller has since replaced, it isn't.
        pin-awaited? (boolean (and pinned
                                   (or pin-listed?
                                       (:new? pinned)
                                       (some pin-item? full-choices))))
        pin-gone? (boolean (and pinned
                                (or (not pin-awaited?)
                                    (and (not pin-listed?)
                                         (pin-let-go? pinned saved-choices)))))
        _ (hooks/use-effect!
           (fn []
             (when pin-gone?
               (compare-and-set! *pinned pinned nil)))
           [pinned pin-gone?])
        choose-result! (fn [raw-chosen e]
                         (util/stop-propagation e)
                         (when clear-input-on-chosen?
                           (reset! *input ""))
                         (let [chosen (extract-chosen-fn raw-chosen)
                               deselect? (and multiple-choices? (contains? selected-choices chosen))
                               pick-id (random-uuid)
                               pick {:id pick-id
                                     :value chosen
                                     :deselect? deselect?
                                     :single? (not multiple-choices?)}]
                           ;; The list changes under the pick: the query is
                           ;; cleared now, and the caller's save re-sorts it
                           ;; later, frames or seconds. Its row stays the
                           ;; highlighted one, and no row while it isn't
                           ;; listed, not whichever lands where it was. A new
                           ;; query, the user moving the highlight, closing or
                           ;; reopening the list, an unchecking saved or a save
                           ;; failing ends it.
                           (reset! *pinned
                                   (if (= raw-chosen new-option)
                                     {:id pick-id
                                      :new? true
                                      :text input}
                                     {:id pick-id
                                      :value chosen
                                      :deselect? deselect?
                                      :was-chosen? (contains? saved-choices chosen)}))
                           ;; Shown at once, in this frame: checked or not,
                           ;; and where the caller's items put it, until the
                           ;; save lands, or fails.
                           (swap! *picks conj pick)
                           (let [chosen-choices (pick-choices selected-choices pick)
                                 result (if multiple-choices?
                                          (when on-chosen (on-chosen chosen (not deselect?) chosen-choices e))
                                          (do
                                            (when (and close-modal? (not multiple-choices?))
                                              (state/close-modal!))
                                            (when on-chosen
                                              (on-chosen chosen true chosen-choices e))))
                                 ;; this pick's pin, not a later pick's
                                 update-pin! (fn [f]
                                               (swap! *pinned
                                                      (fn [pin]
                                                        (if (= pick-id (:id pin)) (f pin) pin))))
                                 saved! (fn []
                                          (swap! *picks
                                                 (fn [picks]
                                                   (mapv #(cond-> %
                                                            (= pick-id (:id %))
                                                            (assoc :settled? true
                                                                   :saved-then (hooks/deref *saved-choices)))
                                                         picks))))]
                             (if (and (some? result) (fn? (.-then ^js result)))
                               (.then ^js result
                                      (fn [_]
                                        (update-pin! #(assoc % :settled? true))
                                        (saved!))
                                      (fn [error]
                                        ;; nothing to wait for: the first row's
                                        ;; highlighted again, for ↵
                                        (update-pin! (constantly nil))
                                        ;; and the pick's undone
                                        (swap! *picks (fn [picks] (filterv #(not= pick-id (:id %)) picks)))
                                        ;; still the caller's to handle
                                        (js/Promise.reject error)))
                               (saved!)))))
        input-opts* (if (fn? input-opts) (input-opts (empty? search-result)) input-opts)
        input-opts' (if choose-first-on-enter?
                      (let [on-key-down (:on-key-down input-opts*)]
                        (assoc input-opts*
                               :on-key-down
                               (fn [e]
                                 (if (and (= "Enter" (util/ekey e)) (seq search-result))
                                   (do
                                     (util/stop e)
                                     (choose-result! (first search-result) e))
                                   (when on-key-down
                                     (on-key-down e))))))
                      input-opts*)
        ;; the input names the list it controls and its highlighted row
        input-opts' (if dropdown?
                      input-opts'
                      (merge {:role "combobox"
                              :aria-expanded true
                              :aria-controls listbox-id
                              :aria-autocomplete "list"}
                             input-opts'))
        input-container (or
                         input-container
                         (search-input *input
                                       {:prompt-key prompt-key
                                        :input-default-placeholder input-default-placeholder
                                        :input-opts input-opts'
                                        :on-input on-input}))
        results-container-f (fn []
                              (if loading?
                                [:div.px-1.py-2
                                 (ui/loading (t :ui/loading))]
                                [:div
                                 {:class (when (seq search-result) "py-1")}
                                 [:div {:role "listbox"
                                        :id listbox-id}
                                  (combobox/combobox
                                   search-result
                                   {:show-search-input? true
                                    :show-separator? false
                                    :grouped? grouped?
                                    :width :default
                                    :item-render item-cp
                                    :item-renderer-config (when (not item-cp)
                                                            (create-item-renderer-config multiple-choices? selected-choices extract-chosen-fn))
                                    :item-props-fn (fn [item _idx chosen?]
                                                     {:role "option"
                                                      :aria-selected chosen?
                                                      :aria-checked (when multiple-choices?
                                                                      (contains? selected-choices (extract-chosen-fn item)))})
                                    :combobox-input-fn #(js/document.querySelector (str "input[aria-controls=\"" listbox-id "\"]"))
                                    :on-chosen choose-result!
                                    :pinned (when pin-awaited?
                                              {:id (:id pinned) :item? pin-item?})
                                    :empty-placeholder (empty-placeholder t)})]

                                 (when (and multiple-choices? (fn? on-apply))
                                   [:div.p-4 (ui/button (t :ui/apply)
                                                        {:small? true
                                                         :on-pointer-down (fn [e]
                                                                            (util/stop e)
                                                                            (when @*toggle (@*toggle))
                                                                            (on-apply selected-choices)
                                                                            (when close-modal? (state/close-modal!)))})])]))]
    [:div.cp__select
     (merge {:class "cp__select-main"}
            host-opts)

     (if dropdown?
       (ui/dropdown
        (if (fn? input-container) input-container (fn [] input-container))
        results-container-f
        {:initial-open? initial-open?
         :*toggle-fn *toggle
         :on-toggle (fn [_] (reset! *pinned nil))})
       [:<>
        (if (fn? input-container) (input-container) input-container)
        (results-container-f)])]))

(defn select-config
  "Config that supports multiple types (uses) of this component. To add a new
  type, add a key with the value being a map with the following keys:

  * :items-fn - fn that returns items with a :value key that are used for the
    fuzzy search and selection. Items can have an optional :id and are displayed
    lightly for a given item.
  * :on-chosen - fn that is given item when it is chosen.
  * :empty-placeholder (optional) - fn that returns hiccup html to render if no
    matched graphs found.
  * :prompt-key (optional) - dictionary keyword that prompts when components is
    first open. Defaults to :select/default-prompt."
  []
  {:graph-open
   {:items-fn (fn []
                (->>
                 (state/get-repos)
                 (remove (fn [{:keys [url]}]
                           (or (config/demo-graph? url)
                               (= url (state/get-current-repo)))))
                 (map (fn [{:keys [url]}]
                        {:value (text-util/get-graph-name-from-path url)
                         :id (config/get-repo-dir url)
                         :graph url}))))
    :prompt-key :graph.switch/select-prompt
    :on-chosen #(state/pub-event! [:graph/switch (:graph %)])
    :empty-placeholder (fn [t]
                         [:div.px-4.py-2
                          [:div.mb-2 (t :graph.switch/empty-desc)]
                          (ui/button
                           (t :graph.switch/add-graph-action)
                           :href (rfe/href :graphs)
                           :on-click state/close-modal!)])}
   :graph-remove
   {:items-fn (fn []
                (->> (state/get-repos)
                     (remove (fn [{:keys [url]}]
                               (config/demo-graph? url)))
                     (map (fn [{:keys [url] :as original-graph}]
                            {:value (text-util/get-graph-name-from-path url)
                             :id (config/get-repo-dir url)
                             :graph url
                             :original-graph original-graph}))))
    :on-chosen #(repo-handler/remove-repo! (:original-graph %))}
   :db-graph-replace
   {:items-fn (fn []
                (let [current-repo (state/get-current-repo)]
                  (->> (state/get-repos)
                       (remove (fn [{:keys [url]}]
                                ;; Can't replace current graph as ui wouldn't reload properly
                                 (= url current-repo)))
                       (map (fn [{:keys [url] :as original-graph}]
                              {:value (text-util/get-graph-name-from-path url)
                               :id (config/get-repo-dir url)
                               :graph url
                               :original-graph original-graph})))))
    :on-chosen #(dev-common-handler/import-chosen-graph (:graph %))}})

(defn dialog-select!
  [select-type]
  (when select-type
    (let [select-type-config (get (select-config) select-type)
          on-chosen' (:on-chosen select-type-config)]
      (shui/dialog-open!
       #(select (-> select-type-config
                    (assoc :on-chosen (fn [it]
                                        (on-chosen' it)
                                        (shui/dialog-close-all!)))
                    (select-keys [:on-chosen :empty-placeholder :prompt-key])
                    (assoc :items ((:items-fn select-type-config)))))
       {:id :ls-select-modal
        :close-btn?  false
        :align :top
        :content-props {:class "ls-dialog-select"}}))))
