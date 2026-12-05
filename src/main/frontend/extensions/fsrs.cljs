(ns frontend.extensions.fsrs
  "Flashcards functions based on FSRS, only works in db-based graphs"
  (:require ["ts-fsrs" :as ts-fsrs]
            [clojure.string :as string]
            [frontend.commands :as commands]
            [frontend.components.block :as component-block]
            [frontend.components.block.breadcrumb :as block-breadcrumb]
            [frontend.components.macro :as component-macro]
            [frontend.context.i18n :refer [t]]
            [frontend.db.async :as db-async]
            [frontend.handler.block :as block-handler]
            [frontend.handler.editor :as editor-handler]
            [frontend.handler.property :as property-handler]
            [frontend.handler.route :as route-handler]
            [frontend.modules.shortcut.core :as shortcut]
            [frontend.state :as state]
            [frontend.ui :as ui]
            [frontend.util :as util]
            [frontend.util.entity :as entity]
            [lambdaisland.glogi :as log]
            [logseq.db.frontend.content :as db-content]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.ui :as shui]
            [promesa.core :as p]
            [io.factorhouse.hsx.core :as hsx]))

(commands/register-slash-command
 (fn []
   [(t :editor.slash/cloze)
    [[:editor/input "{{cloze }}" {:backward-pos 2}]]
    nil
    :icon/brackets-contain]))

;; ---------------------------------------------------------------------------
;; ts-fsrs bridge
;;
;; Card state is stored in :logseq.property.fsrs/state as an EDN map with epoch
;; millis for instants; :logseq.property.fsrs/due is a separate property because
;; the db worker queries it directly. ts-fsrs works on camelCase JS objects with
;; real Date instances, so every crossing goes through card->js / js->card and
;; the stored shape stays plain EDN.
;; ---------------------------------------------------------------------------

(def ^:private desired-retention 0.9)
(def ^:private maximum-interval 36500)
(def ^:private learning-steps ["1m" "10m"])
(def ^:private relearning-steps ["10m"])

(defn- scheduler-config
  []
  #js {:desiredRetention desired-retention
       :maximumInterval  maximum-interval
       :learningSteps    (clj->js learning-steps)
       :relearningSteps  (clj->js relearning-steps)
       ;; Deterministic intervals keep due hints and tests reproducible.
       :enableFuzz       false})

(defonce ^:private *scheduler (atom nil))

(defn- <scheduler
  "FSRS-7 scheduler. Building it is async, so create it once and reuse the
  promise; a failed build is retried on the next review."
  []
  (or @*scheduler
      (let [*p (p/catch
                (p/then (ts-fsrs/DefaultScheduler (scheduler-config)) identity)
                (fn [error]
                  (reset! *scheduler nil)
                  (p/rejected error)))]
        (reset! *scheduler *p)
        *p)))

(def ^:private rating->num {:again 1 :hard 2 :good 3 :easy 4})
(def ^:private num->rating (into {} (map (fn [[rating n]] [n rating])) rating->num))

(def ^:private state->num {:new 0 :learning 1 :review 2 :relearning 3})
(def ^:private num->state (into {} (map (fn [[state n]] [n state])) state->num))

(defn- state->status
  "The scheduleStatus ts-fsrs pairs with a card state."
  [state]
  (case state
    :new "new"
    :review "review"
    :relearning "learning"
    "learning"))

(defn- elapsed-days
  "Days since the previous review, 0 for a card that was never rated."
  [card reviewed-at]
  (if-let [last-review (:last-review card)]
    (/ (- (.getTime reviewed-at) last-review) 86400000)
    0))

(defn- ->revlog-entry
  "The row appended to the SQLite review log for one rating: what the scheduler
  saw (rating, elapsed days, state before) and what it decided (interval,
  memory state)."
  [block-entity card next-card rating reviewed-at duration-ms]
  (let [review-time (.getTime reviewed-at)]
    {:card-uuid (str (:block/uuid block-entity))
     :review-time review-time
     :rating (get rating->num rating)
     :state-before (get state->num (:state card) 0)
     :state-after (get state->num (:state next-card) 0)
     :elapsed-days (elapsed-days card reviewed-at)
     :scheduled-days (:scheduled-days next-card)
     :duration-ms duration-ms
     ;; JS reports -480 for UTC+8; flip it to the offset convention the
     ;; FSRS optimizer bindings use (+480).
     :tz-offset-min (- (.getTimezoneOffset (js/Date. review-time)))
     :memory {:stability (:stability next-card)
              :stabilityFast (:stability-fast next-card)
              :difficulty (:difficulty next-card)}}))

(defn- <append-review!
  "Append one review to the graph's SQLite review log. Not wrapped in a catch
  here so callers decide whether a log failure may be swallowed."
  [repo block-entity card next-card rating reviewed-at duration-ms]
  (state/<invoke-db-worker :thread-api/fsrs-append-review
                           repo
                           (->revlog-entry block-entity card next-card rating reviewed-at duration-ms)))

(defn- ->js-date
  [time]
  (cond
    (instance? js/Date time) time
    (some? time) (js/Date. time)))

(defn- ->inst-ms
  [^js date]
  (when (instance? js/Date date) (.getTime date)))

(defn- card->js
  [{:keys [stability stability-fast difficulty state schedule-status reps lapses
           scheduled-days learning-step last-review due card-id]}]
  #js {:stability      (or stability 0)
       :stabilityFast  (or stability-fast stability 0)
       :difficulty     (or difficulty 0)
       :state          (get state->num state 0)
       :scheduleStatus (or schedule-status (state->status state))
       :dueAt          (or (->js-date due) (js/Date.))
       :lastReviewAt   (->js-date last-review)
       :cardId         (or card-id "")
       :reps           (or reps 0)
       :lapses         (or lapses 0)
       :scheduledDays  (or scheduled-days 0)
       :learningSteps  (or learning-step 0)})

(defn- js->card
  [^js card]
  {:stability       (.-stability card)
   :stability-fast  (.-stabilityFast card)
   :difficulty      (.-difficulty card)
   :state           (get num->state (.-state card) :new)
   :schedule-status (.-scheduleStatus card)
   :reps            (.-reps card)
   :lapses          (.-lapses card)
   :scheduled-days  (.-scheduledDays card)
   :learning-step   (.-learningSteps card)
   :card-id         (.-cardId card)
   :last-review     (->inst-ms (.-lastReviewAt card))
   :due             (->inst-ms (.-dueAt card))})

(defn- tag-ident
  [tag]
  (cond
    (keyword? tag) tag
    (map? tag) (:db/ident tag)
    :else nil))

(defn- tag-extends
  [tag]
  (when (map? tag)
    (let [extends (:logseq.property.class/extends tag)]
      (cond
        (sequential? extends) extends
        (some? extends) [extends]
        :else nil))))

(defn- tag-or-extends-card?
  "True when `tag` is Card or any ancestor in :logseq.property.class/extends is Card.
  Matches worker `get-structured-children` of :logseq.class/Card."
  [tag]
  (loop [tags (list tag)
         seen #{}]
    (when-let [current (first tags)]
      (let [ident (tag-ident current)]
        (cond
          (= :logseq.class/Card ident) true
          (contains? seen ident) (recur (rest tags) seen)
          :else (recur (concat (rest tags) (tag-extends current))
                       (cond-> seen ident (conj ident))))))))

(defn- card-block?
  [block]
  (boolean (some tag-or-extends-card? (:block/tags block))))

(defn- new-card-map
  "A fresh FSRS-7 card anchored at the block creation time, so a card created
  last week is already due instead of waiting for its first rating."
  [block-entity]
  (let [created-at (or (:block/created-at block-entity) (js/Date.now))]
    {:stability      0
     :stability-fast 0
     :difficulty     0
     :state          :new
     :schedule-status "new"
     :card-id        (str (:block/uuid block-entity))
     :reps           0
     :lapses         0
     :scheduled-days 0
     :learning-step  0
     :last-review    nil
     :due            created-at}))

(defn- upgrade-stored-card
  "Fill in what the cljc-fsrs scheduler never wrote: FSRS-7 keeps a fast
  stability (seeded from stability, which is the library default), plus an
  explicit card id, learning step and schedule status."
  [block-entity fsrs-state due]
  (let [state (or (:state fsrs-state) :new)]
    (cond-> (assoc fsrs-state :due due :state state)
      (nil? (:stability-fast fsrs-state))
      (assoc :stability-fast (or (:stability fsrs-state) 0))

      (nil? (:learning-step fsrs-state))
      (assoc :learning-step 0)

      (nil? (:schedule-status fsrs-state))
      (assoc :schedule-status (state->status state))

      (nil? (:last-review fsrs-state))
      (assoc :last-review (:last-repeat fsrs-state))

      (nil? (:card-id fsrs-state))
      (assoc :card-id (str (:block/uuid block-entity))))))

(defn- block->card-map
  "fsrs card-map for a block already known to be a card.
  Falls back to a fresh card when the block has no stored state or due date."
  [block-entity]
  (let [fsrs-state (:logseq.property.fsrs/state block-entity)
        fsrs-due   (:logseq.property.fsrs/due block-entity)]
    (if (and fsrs-state fsrs-due)
      (upgrade-stored-card block-entity fsrs-state fsrs-due)
      (new-card-map block-entity))))

(defn- get-card-map
  "Return nil if block is not #Card and does not have a tag that extends Card."
  [block-entity]
  (when (card-block? block-entity)
    (block->card-map block-entity)))

(defn- <review-card
  "Review `card` with `rating` at `now` and return the next card map."
  [card rating now]
  (p/let [scheduler (<scheduler)
          result    (.review ^js scheduler #js {:card  (card->js card)
                                            :grade (get rating->num rating)
                                            :now   now})]
    (js->card (.-card ^js result))))

(defn- <preview-dues
  "Due millis for every rating when `card` is reviewed now."
  [card]
  (p/let [scheduler (<scheduler)
          preview   (.preview ^js scheduler #js {:card (card->js card)
                                             :now  (js/Date.)})]
    (into {}
          (map (fn [^js entry]
                 (let [^js preview-card (.-card entry)]
                   [(get num->rating (.-grade entry))
                    (->inst-ms (.-dueAt preview-card))])))
          (array-seq (js/Array.from preview)))))

(def ^:private max-rating-history 50)

(defonce ^:private *rating-history (atom []))

(defn- remember-rating!
  "Push a rating onto the review session's own undo stack. It is deliberately
  not part of the outliner undo stack, which only knows about graph tx."
  [entry]
  (swap! *rating-history
         (fn [history]
           (vec (take-last max-rating-history (conj history entry))))))

(defn- repeat-card!
  [repo block-id rating duration-ms]
  (let [eid (if (uuid? block-id) [:block/uuid block-id] block-id)
        reviewed-at (js/Date.)]
    (p/let [block-entity (state/<invoke-db-worker :thread-api/pull
                                                  repo
                                                  '[* {:block/tags [:db/ident
                                                                    {:logseq.property.class/extends ...}]}]
                                                  eid)]
      (when-let [card-map (get-card-map block-entity)]
        (p/let [next-card (<review-card card-map rating reviewed-at)]
          (p/do!
           (property-handler/set-block-properties!
            (:block/uuid block-entity)
            {:logseq.property.fsrs/state (-> next-card
                                             (dissoc :due)
                                             (assoc :logseq/last-rating rating))
             :logseq.property.fsrs/due (:due next-card)})
           (remember-rating!
            {:repo repo
             :block-uuid (:block/uuid block-entity)
             :card-uuid (str (:block/uuid block-entity))
             :review-time (.getTime reviewed-at)
             :previous-state (:logseq.property.fsrs/state block-entity)
             :previous-due (:logseq.property.fsrs/due block-entity)})
           ;; The log is written after the card state and never fails the rating.
           (p/catch
            (<append-review! repo block-entity card-map next-card rating reviewed-at duration-ms)
            (fn [error]
              (log/error :fsrs/review-log-failed
                         {:block-uuid (:block/uuid block-entity)
                          :rating rating
                          :error error})))))))))

(declare update-due-cards-count!)

(defn- rate-card!
  "Persist a rating and refresh the sidebar due-cards counter."
  [repo block-id rating duration-ms]
  (p/catch
   (p/do!
    (repeat-card! repo block-id rating duration-ms)
    (update-due-cards-count!))
   (fn [error]
     (log/error :fsrs/rate-card-failed
                {:block-id block-id :rating rating :error error}))))

(def ^:private max-review-duration-ms 300000)

(defn- review-duration-ms
  "Milliseconds the card was on screen, rounded and clamped to
  [0, max-review-duration-ms] so an idle tab cannot poison the timing data."
  [shown-at now]
  (if (number? shown-at)
    (-> (- now shown-at)
        (js/Math.round)
        (max 0)
        (min max-review-duration-ms))
    0))

(defn- <delete-review!
  [repo card-uuid review-time]
  (state/<invoke-db-worker :thread-api/fsrs-delete-review repo card-uuid review-time))

(defn undo-rating!
  "Undo the latest rating: restore the card's previous FSRS state and delete the
  review-log row that rating appended. A failed log delete is logged and does
  not block the state restore."
  []
  (if-let [{:keys [repo block-uuid card-uuid review-time previous-state previous-due]
            :as entry}
           (peek @*rating-history)]
    (p/do!
     (swap! *rating-history pop)
     (if (some? previous-state)
       (property-handler/set-block-properties!
        block-uuid
        {:logseq.property.fsrs/state previous-state
         :logseq.property.fsrs/due previous-due})
       (p/do!
        (property-handler/remove-block-property! block-uuid :logseq.property.fsrs/state)
        (property-handler/remove-block-property! block-uuid :logseq.property.fsrs/due)))
     (p/catch
      (<delete-review! repo card-uuid review-time)
      (fn [error]
        (log/error :fsrs/review-log-delete-failed
                   {:card-uuid card-uuid :review-time review-time :error error})))
     (update-due-cards-count!)
     entry)
    (p/resolved nil)))

(defn- requeue-undone-card
  "Put the undone card back at index in the review queue, deduped.
  Returns [block-ids next-index] so the caller shows that card immediately."
  [block-ids index block-uuid]
  (let [ids (vec (remove #(= % block-uuid) (or block-ids [])))
        pos (max 0 (min (or index 0) (count ids)))]
    [(vec (concat (take pos ids) [block-uuid] (drop pos ids))) pos]))

(defn- <get-due-card-block-ids
  [repo cards-id]
  (state/<invoke-db-worker :thread-api/get-fsrs-due-card-block-ids repo cards-id))

(defn- <get-card-block-ids
  "Block uuids of all cards in the scope of `cards-id`, whether due or not."
  [repo cards-id]
  (state/<invoke-db-worker :thread-api/get-fsrs-card-block-ids repo cards-id))

(defn- global-cards-id?
  [cards-id]
  (contains? #{:global "global"} cards-id))

(defn- selected-cards-title
  [all-cards cards-id]
  (or (some (fn [card]
              (when (= (:db/id card) cards-id)
                (:block/title card)))
            all-cards)
      (some (fn [card]
              (when (= (:db/id card) :global)
                (:block/title card)))
            all-cards)
      (t :flashcard/all-cards)))

(defn- <create-cards-block!
  []
  (p/let [today-page-title (db-async/<get-today-journal-title (state/get-current-repo))]
    (editor-handler/api-insert-new-block! ""
                                          {:page today-page-title
                                           :properties {:block/tags #{:logseq.class/Cards}}
                                           :sibling? false
                                           :end? true})))

(defn- btn-with-shortcut [{:keys [shortcut id btn-text due on-click class show-due? mobile?]
                           :or {show-due? true}}]
  (let [bg-class (case id
                   "card-again" "primary-red"
                   "card-hard" "primary-purple"
                   "card-good" "primary-logseq"
                   "card-easy" "primary-green"
                   nil)]
    [:div.flex.flex-row.items-center.gap-2
     {:class (when mobile? "w-full")}
     (shui/button
      (cond->
       {:variant :outline
        :auto-focus false
        :size :sm
        :id id
        :class (str id " " class " "
                    (if mobile?
                      "!w-full !min-h-[48px] !px-4 !py-3 rounded-xl text-base justify-center "
                      "!px-2 !py-1 ")
                    "bg-primary/5 hover:bg-primary/10
        border-primary opacity-90 hover:opacity-100 " bg-class)
        :on-pointer-down (fn [e] (util/stop-propagation e))
        :on-click (fn [_e] (js/setTimeout #(on-click) 10))}
        (not mobile?)
        (assoc :title (t :flashcard/shortcut-tooltip shortcut)))
      [:div.flex.flex-row.items-center.gap-1
       [:span btn-text]
       (when-not (or mobile? (util/sm-breakpoint?))
         [:span.scale-90 (shui/shortcut shortcut)])])
     (when (and show-due? (number? due) (> due (js/Date.now)))
       [:div.text-sm.opacity-50 (util/human-time due {:ago? false})])]))

(defn- has-cloze?
  [block]
  (string/includes? (:block/title block) "{{cloze "))

(defn- phase->next-phase
  [block phase]
  (let [cloze? (has-cloze? block)]
    (case phase
      :init
      (if cloze? :show-cloze :show-answer)
      :show-cloze
      (if cloze? :show-answer :init)
      :show-answer
      :init)))

(def ^:private ratings
  [:again :hard :good :easy])

(def ^:private rating->shortcut
  {:again "1"
   :hard  "2"
   :good  "3"
   :easy  "4"})

(defn- rating-key
  [rating]
  (keyword "flashcard.rating" (name rating)))

(defn- rating-desc-key
  [rating]
  (keyword "flashcard.rating" (str (name rating) "-desc")))

(defn- rating-label
  [rating]
  (t (rating-key rating)))

(defn- rating-btns
  [rate! dues opts]
  [:div.flex.flex-row.items-center.gap-8.flex-wrap
   {:class (when (:mobile? opts) "ls-mobile-card-rating-buttons")}
   (mapv
    (fn [rating]
      (btn-with-shortcut {:btn-text (rating-label rating)
                          :shortcut (rating->shortcut rating)
                          :due (get dues rating)
                          :show-due? (not (:mobile? opts))
                          :mobile? (:mobile? opts)
                          :id (str "card-" (name rating))
                          :on-click #(rate! rating)}))
    ratings)
   (when-not (:mobile? opts)
     (shui/button
      {:variant :ghost
       :size :sm
       :class "!px-0 text-muted-foreground !h-4"
       :on-click (fn [e]
                   (shui/popup-show! (.-target e)
                                     (fn []
                                       [:div.p-4.max-w-lg
                                        (for [rating ratings]
                                          ^{:key (name rating)}
                                          [:dl
                                           [:dt (t (rating-key rating))]
                                           [:dd (t (rating-desc-key rating))]])])
                                     {:align "start"}))}
      (ui/icon "info-circle")))])

(hsx/defc ^:private card-view
  [repo block-id *card-index *phase *session-tick opts]
  (let [*block (hooks/use-memo #(atom nil) [repo block-id])
           [block] (hooks/use-atom *block)
           [phase] (hooks/use-atom *phase)
           [_card-index] (hooks/use-atom *card-index)
           [session-tick] (hooks/use-atom *session-tick)
           *dues (hooks/use-memo #(atom nil) [repo block-id])
           [dues] (hooks/use-atom *dues)
           *shown-at (hooks/use-memo #(atom nil) [repo block-id])]
       (hooks/use-effect!
        (fn []
          (reset! *block nil)
          (p/let [result (db-async/<get-block repo block-id {:children? true})]
            (reset! *block result)))
        [repo block-id])
       (hooks/use-effect!
        (fn []
          (reset! *dues nil)
          (when-let [card-map (get-card-map block)]
            (p/let [due-by-rating (<preview-dues card-map)]
              (reset! *dues due-by-rating))))
        [block])
       ;; Answer timing starts when the card is shown, and restarts whenever the
       ;; session asks for a fresh answer (undo, practice again).
       (hooks/use-effect!
        (fn [] (reset! *shown-at (js/performance.now)))
        [block session-tick])
       (when block
         (let [next-phase (phase->next-phase block phase)
               rate! (fn [rating]
                       (rate-card! repo (:db/id block) rating
                                   (review-duration-ms @*shown-at (js/performance.now)))
                       (swap! *card-index inc)
                       (reset! *phase :init))]
             [:div.ls-card.content.flex.flex-col.overflow-hidden
              {:class (when (:mobile? opts) "ls-mobile-card")}
              [:div.ls-card-scroll.flex-1.min-h-0.overflow-y-auto.overflow-x-hidden
               [:div.mb-4.ml-2.opacity-70.text-sm
                (block-breadcrumb/breadcrumb {} repo (:block/uuid block) {:block block})]
               (let [option (case phase
                              :init
                              {:hide-children? true}
                              :show-cloze
                              {:show-cloze? true
                               :hide-children? true}
                              {:show-cloze? true
                               :ignore-block-collapsed? true})]
                 (component-block/blocks-container option [block]))]
              [:div.mt-8.pb-2.shrink-0
               {:class (when (:mobile? opts) "ls-mobile-card-actions")}
               (if (contains? #{:show-cloze :show-answer} next-phase)
                 (btn-with-shortcut {:btn-text (case next-phase
                                                 :show-answer
                                                 (t :flashcard.review/show-answers)
                                                 :show-cloze
                                                 (t :flashcard.review/show-clozes)
                                                 :init
                                                 (t :flashcard.review/hide-answers))
                                     :shortcut "s"
                                     :mobile? (:mobile? opts)
                                     :id "card-answers"
                                     :on-click #(swap! *phase
                                                       (fn [phase]
                                                         (phase->next-phase block phase)))})
                 [:div.flex.justify-center (rating-btns rate! dues opts)])]
               ]))))

(declare update-due-cards-count)
(hsx/defc ^:large-vars/cleanup-todo cards-view
  [initial-cards-id opts*]
  (let [repo (state/get-current-repo)
        opts (or opts* {})
        mobile? (:mobile? opts)
        *cards-id (hooks/use-memo #(atom (or initial-cards-id :global)) [])
        [cards-id] (hooks/use-atom *cards-id)
        *cards-list (hooks/use-memo #(atom [{:db/id :global
                                             :block/title (t :flashcard/all-cards)}]) [])
        [cards-list] (hooks/use-atom *cards-list)
        all-cards (or cards-list
                      [{:db/id :global
                        :block/title (t :flashcard/all-cards)}])
        *block-ids (hooks/use-memo #(atom nil) [])
        [block-ids] (hooks/use-atom *block-ids)
        *all-block-ids (hooks/use-memo #(atom nil) [])
        [all-block-ids] (hooks/use-atom *all-block-ids)
        *loading? (hooks/use-memo #(atom nil) [])
        [loading?] (hooks/use-atom *loading?)
        *card-index (hooks/use-memo #(atom 0) [])
        [card-index] (hooks/use-atom *card-index)
        *phase (hooks/use-memo #(atom :init) [])
        *session-tick (hooks/use-memo #(atom 0) [])
        [rating-history] (hooks/use-atom *rating-history)
        ;; Undo lives on the session so it also works once the last card was
        ;; rated and the queue is empty: the card goes back to the front and the
        ;; view swaps straight back to it, unflipped, with a fresh answer timer.
        undo! (fn []
                (p/let [entry (undo-rating!)]
                  (when entry
                    (let [[ids pos] (requeue-undone-card
                                     @*block-ids @*card-index (:block-uuid entry))]
                      (reset! *block-ids ids)
                      (reset! *card-index pos)
                      (reset! *phase :init)
                      (swap! *session-tick inc)))))
        practice-again! (fn []
                          (reset! *card-index 0)
                          (reset! *phase :init)
                          (swap! *session-tick inc)
                          (reset! *block-ids all-block-ids))
        progress-label (str (min (inc card-index) (count block-ids)) "/" (count block-ids))
        select-card! (fn [v]
                       (reset! *cards-id v)
                       (let [cards-id' (when-not (global-cards-id? v) v)]
                         (p/let [result (<get-due-card-block-ids repo cards-id')
                                 all-result (<get-card-block-ids repo cards-id')]
                           (reset! *card-index 0)
                           (reset! *phase :init)
                           (reset! *all-block-ids all-result)
                           (reset! *block-ids result))))]
    (shortcut/use-shortcut-handler! :shortcut.handler/cards
                                    {:cards-id initial-cards-id
                                     :opts opts})
    ;; Anki-style undo: a plain "z" while reading a card. It stays out of the
    ;; editor and out of mod+z, which is the outliner's own undo.
    (hooks/use-effect!
     (fn []
       (let [handler (fn [^js e]
                       (when (and (= "z" (.-key e))
                                  (not (or (.-ctrlKey e) (.-metaKey e)
                                           (.-altKey e) (.-shiftKey e)))
                                  (not (.-repeat e))
                                  (not (state/editing?))
                                  (seq @*rating-history))
                         (undo!)))]
         (.addEventListener js/document "keydown" handler)
         (fn [] (.removeEventListener js/document "keydown" handler))))
     [repo])
    (hooks/use-effect!
     (fn []
       (reset! *loading? true)
       (p/let [cards-class (state/<invoke-db-worker :thread-api/pull repo [:db/id] :logseq.class/Cards)
               result (<get-due-card-block-ids repo initial-cards-id)
               all-result (<get-card-block-ids repo initial-cards-id)]
         (reset! *all-block-ids all-result)
         (reset! *block-ids result)
         (reset! *loading? false)
         (when-let [cards-class-id (:db/id cards-class)]
           (p/let [cards (db-async/<get-tag-objects repo cards-class-id)
                   cards (p/all (map (fn [block]
                                        (if-not (string/blank? (:block/title block))
                                          block
                                          (when-let [query-block-id (:logseq.property/query-id block)]
                                            (p/let [query-block (db-async/<get-block repo query-block-id {:children? false})]
                                              (assoc block :block/title
                                                     (db-content/recur-replace-uuid-in-block-title query-block))))))
                                      cards))]
             (reset! *cards-list (concat [{:db/id :global
                                           :block/title (t :flashcard/all-cards)}]
                                         (remove
                                          (fn [card]
                                            (string/blank? (:block/title card)))
                                          cards))))))
       #(do
          (when-let [on-header-change (:on-header-change opts)]
            (on-header-change nil))
          (when-let [on-selector-change (:on-selector-change opts)]
            (on-selector-change nil))
          (update-due-cards-count)))
     [])
    (when (false? loading?)
      (when mobile?
        (when-let [on-header-change (:on-header-change opts)]
          (on-header-change {:title (selected-cards-title all-cards cards-id)
                             :progress progress-label}))
        (when-let [on-selector-change (:on-selector-change opts)]
          (on-selector-change {:cards all-cards
                               :cards-id cards-id
                               :select-card! select-card!})))
      [:div#cards-modal.flex.flex-col.gap-8.flex-1.min-h-0
       (when-not mobile?
         [:div.flex.flex-row.items-center.gap-2
          (shui/select
           {:on-value-change select-card!
            :default-value cards-id}
           (shui/select-trigger
            {:class "!px-2 !py-0 !h-8 w-64"}
            (shui/select-value
             {:placeholder (t :flashcard/select-cards)}))
           (shui/select-content
            (shui/select-group
             (for [card-entity all-cards]
               (shui/select-item {:value (:db/id card-entity)}
                                 (:block/title card-entity))))))
          (shui/button
           {:variant :ghost
            :id "ls-cards-add"
            :size :sm
            :title (t :flashcard/add-query)
            :class "!px-1 text-muted-foreground"
            :on-click (fn []
                        (p/let [saved-block (<create-cards-block!)]
                          (shui/dialog-close!)
                          (when saved-block
                            (route-handler/redirect-to-page! (:block/uuid saved-block)
                                                             {}))))}
           (ui/icon "plus"))
          [:span.text-sm.opacity-50.whitespace-nowrap progress-label]])
       [:div.flex.justify-center
        (ui/button (t :flashcard.review/undo)
                   {:icon "corner-up-left"
                    :variant :ghost
                    :size :sm
                    :disabled (empty? rating-history)
                    :on-click #(undo!)})]
       (let [block-id (nth block-ids card-index nil)]
         (cond
           block-id
           [:div.flex.flex-col.flex-1.min-h-0
            ^{:key (str "card-" block-id)}
            [card-view repo block-id *card-index *phase *session-tick opts]]

           (empty? block-ids)
           (if (empty? all-block-ids)
             [:div.ls-card.content.ml-2
              [:h2.font-medium (t :flashcard.empty/title)]

              [:div
               [:p (t :flashcard.empty/desc "#Card")]]]
             [:div.ls-card.content.ml-2
              [:h2.font-medium (t :flashcard.empty/no-due-title)]

              [:div
               [:p (t :flashcard.empty/no-due-desc)]]

              [:div.mt-4
               (shui/button
                {:variant :outline
                 :size :sm
                 :id "card-practice-again"
                 :on-click (fn [_e] (practice-again!))}
                (t :flashcard.review/practice-again))]])

           :else
           [:div.ls-card.content.ml-2
            [:p (t :flashcard.review/finished)]

            (when (seq all-block-ids)
              [:div.mt-4
               (shui/button
                {:variant :outline
                 :size :sm
                 :id "card-practice-again"
                 :on-click (fn [_e] (practice-again!))}
                (t :flashcard.review/practice-again))])]))])))

(defonce ^:private *last-update-due-cards-count-canceler (atom nil))
(defn- update-due-cards-count!
  []
  (let [repo (state/get-current-repo)]
    (p/let [due-cards (<get-due-card-block-ids repo nil)]
      (state/set-state! :srs/cards-due-count (count due-cards)))))

(defn update-due-cards-count
  []
  (when-let [canceler @*last-update-due-cards-count-canceler]
    (canceler)
    (reset! *last-update-due-cards-count-canceler nil))
  (update-due-cards-count!)
  (let [interval-id (js/setInterval update-due-cards-count! (* 3600 1000))
        canceler #(js/clearInterval interval-id)]
    (reset! *last-update-due-cards-count-canceler canceler)
    nil))

(defn- <get-operating-blocks
  [block-ids]
  (when-let [repo (state/get-current-repo)]
    (p/let [blocks (p/all (map #(db-async/<get-block repo % {:children? false}) block-ids))]
      (some->> blocks
               (remove nil?)
               (seq)
               block-handler/get-top-level-blocks
               (remove entity/property?)))))

(defn batch-make-cards!
  ([] (batch-make-cards! (state/get-selection-block-ids)))
  ([block-ids]
   (p/let [blocks (<get-operating-blocks block-ids)
           card-class (state/<invoke-db-worker :thread-api/pull
                                               (state/get-current-repo)
                                               [:db/id]
                                               :logseq.class/Card)]
     (when-let [block-ids (not-empty (map :block/uuid blocks))]
       (property-handler/batch-set-block-property!
        block-ids
        :block/tags
        (:db/id card-class))))))

;;; register cloze macro

(def ^:private cloze-cue-separator "\\\\")

(defn- cloze-parse
  "Parse the cloze content, and return [answer cue]."
  [content]
  (let [parts (string/split content cloze-cue-separator -1)]
    (if (<= (count parts) 1)
      [content nil]
      (let [cue (string/trim (last parts))]
        ;; If there are more than one separator, only the last component is considered the cue.
        [(string/trimr (string/join cloze-cue-separator (drop-last parts))) cue]))))

(hsx/defc cloze-macro-show
  [config options]
  (let [shown?* (hooks/use-memo #(atom (:show-cloze? config)) [])
        [shown?] (hooks/use-atom shown?*)
        ;; Only suppress toggle when the click originates from a child <a>
        ;; element rendered inside the revealed answer (e.g. a page ref).
        ;; An ancestor <a> should not block the toggle.
        toggle! (fn [e]
                  (let [target (.-target e)
                        inner-a (when (instance? js/Element target)
                                  (.closest target "a"))]
                    (when (or (nil? inner-a)
                              (not (.contains (.-currentTarget e) inner-a)))
                      (swap! shown?* not))))
        toggle-key! #(when (contains? #{"Enter" " " "Space" "Spacebar"} (.-key %))
                       (util/stop %)
                       (swap! shown?* not))
        [answer cue] (cloze-parse (string/join ", " (:arguments options)))
        attrs {:role "button"
               :tab-index 0
               :aria-pressed shown?
               :on-click toggle!
               :on-key-down toggle-key!}]
    (if (or shown? (:show-cloze? config))
      [:span.cloze-revealed attrs
       "["
       (component-block/inline-title config answer)
       "]"]
      [:span.cloze attrs
       (if (string/blank? cue)
         "[...]"
         (str "(" cue ")"))])))

(def cloze-macro-name
  "cloze syntax: {{cloze: ...}}"
  "cloze")

;; TODO: support {{cards ...}}
;; (def query-macro-name
;;   "{{cards ...}}"
;;   "cards")

(component-macro/register cloze-macro-name cloze-macro-show)

(comment
  (defn- cards-in-time-range
    [cards start-instant end-instant]
    (assert (and (tick/instant? start-instant)
                 (tick/instant? end-instant))
            [start-instant end-instant])
    (->> cards
         (filter (fn [card] (tick/<= start-instant (:last-repeat card) end-instant)))))

  (defn- cards-today
    [cards]
    (let [date-today (tick/new-date)
          start-instant (tick/instant (tick/at date-today (tick/new-time 0 0)))
          end-instant (tick/instant)]
      (cards-in-time-range cards start-instant end-instant)))

  (defn- cards-recent-7-days
    [cards]
    (let [now-instant (tick/instant)
          date-7-days-ago (tick/date (tick/<< now-instant (tick/new-duration 7 :days)))
          start-instant (tick/instant (tick/at date-7-days-ago (tick/new-time 0 0)))
          end-instant now-instant]
      (cards-in-time-range cards start-instant end-instant)))

  (defn- cards-recent-30-days
    [cards]
    (let [now-instant (tick/instant)
          date-30-days-ago (tick/date (tick/<< now-instant (tick/new-duration 30 :days)))
          start-instant (tick/instant (tick/at date-30-days-ago (tick/new-time 0 0)))
          end-instant now-instant]
      (cards-in-time-range cards start-instant end-instant)))

  (defn- cards-stat
    [cards]
    (let [state-grouped-cards (group-by :state cards)
          state-cards-count (update-vals state-grouped-cards count)
          {new-count :new
           learning-count :learning
           review-count :review
           relearning-count :relearning} state-cards-count
          passed-repeat-count (count (filter #(contains? #{:good :easy} (:logseq/last-rating %)) cards))
          lapsed-repeat-count (count (filter #(contains? #{:again :hard} (:logseq/last-rating %)) cards))
          true-retention-percent (when (seq cards) (/ review-count (count cards)))]
      {:true-retention true-retention-percent
       :passed-repeats passed-repeat-count
       :lapsed-repeats lapsed-repeat-count
       :new-state-cards (or new-count 0)
       :learning-state-cards (or learning-count 0)
       :review-state-cards (or review-count 0)
       :relearning-state-cards (or relearning-count 0)}))

  (defn <cards-stat
    "Some explanations on return value:
  :true-retention, cards in review-state / all-cards-count
  :passed-repeats, last rating is :good or :easy
  :lapsed-repeats, last rating is :again or :hard
  :XXX-state-cards, cards' state is XXX"
    []
    (p/let [repo (state/get-current-repo)
            ;; Retention stats only cover cards that have been scheduled at
            ;; least once, which is exactly the blocks carrying fsrs state.
            all-card-blocks
            (db-async/<q repo {:transact-db? false}
                         '[:find [(pull ?b [*]) ...]
                           :where
                           [?b :logseq.property.fsrs/state]])
            all-cards (map block->card-map all-card-blocks)
            [today-stat
             recent-7-days-stat
             recent-30-days-stat]
            (map cards-stat ((juxt cards-today cards-recent-7-days cards-recent-30-days) all-cards))]
      {:today-stat today-stat
       :recent-7-days-stat recent-7-days-stat
       :recent-30-days-stat recent-30-days-stat})))
