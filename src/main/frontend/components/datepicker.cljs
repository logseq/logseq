(ns frontend.components.datepicker
  "Date picker in the combobox style of the icon picker: a typed-date header
  input with live preview, month/year chips, prev/next and clear buttons, the
  day grid, an optional time row and an optional footer (used by date
  properties for the repeat settings).

  Shared by the editor `/Date picker` command, date/datetime property values,
  view filters and the query builder."
  (:require [clojure.string :as string]
            [datascript.core :as d]
            [frontend.commands :as commands]
            [frontend.components.datepicker.early-enter :as early-enter]
            [frontend.context.i18n :refer [t] :as i18n]
            [frontend.date :as date]
            [frontend.db :as db]
            [frontend.db.async :as db-async]
            [frontend.date.nlp :as nlp]
            [frontend.handler.editor :as editor-handler]
            [frontend.state :as state]
            [frontend.util :as util]
            [io.factorhouse.hsx.core :as hsx]
            [lambdaisland.glogi :as log]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.ui :as shui]
            [promesa.core :as p]))

;; ---------------------------------------------------------------------------
;; Local-date helpers (js/Date only; react-day-picker rejects goog.date.Date)

(def ^:private min-year 1000)
(def ^:private max-year 3000)

(defn- ->day
  [^js d]
  (js/Date. (.getFullYear d) (.getMonth d) (.getDate d)))

(defn- in-range?
  [^js d]
  (<= min-year (.getFullYear d) max-year))

(defn- clamp-day
  [^js d]
  (let [y (.getFullYear d)]
    (cond
      (< y min-year) (js/Date. min-year 0 1)
      (> y max-year) (js/Date. max-year 11 31)
      :else d)))

(defn- ->month
  [^js d]
  (let [d (clamp-day d)]
    (js/Date. (.getFullYear d) (.getMonth d) 1)))

(defn- add-days
  [^js d n]
  (clamp-day (js/Date. (.getFullYear d) (.getMonth d) (+ (.getDate d) n))))

(defn- add-months
  "Moves `n` months, keeping the day of month where possible (Jan 31 + 1 → Feb 28)."
  [^js d n]
  (let [y (.getFullYear d)
        m (+ (.getMonth d) n)
        last-day (.getDate (js/Date. y (inc m) 0))]
    (clamp-day (js/Date. y m (min (.getDate d) last-day)))))

(defn- same-day?
  [^js a ^js b]
  (and a b
       (= (.getFullYear a) (.getFullYear b))
       (= (.getMonth a) (.getMonth b))
       (= (.getDate a) (.getDate b))))

(defn- day-key
  "Matches react-day-picker's `data-day` attribute (yyyy-MM-dd)."
  [^js d]
  (str (.getFullYear d) "-" (util/zero-pad (inc (.getMonth d))) "-" (util/zero-pad (.getDate d))))

(defn- week-starts-on
  "JS weekday (0 = Sunday) the user's week starts on."
  []
  (mod (inc (state/get-start-of-week)) 7))

(defn- start-of-week
  [^js d wso]
  (add-days d (- (mod (- (.getDay d) wso) 7))))

(defn- grid-nav-target
  "Date the grid's keyboard cursor moves to for `key`, mirroring
  react-day-picker's own key map, or nil when `key` isn't a grid key."
  [^js d key shift? wso]
  (case key
    "ArrowLeft" (add-days d -1)
    "ArrowRight" (add-days d 1)
    "ArrowUp" (add-days d -7)
    "ArrowDown" (add-days d 7)
    "PageUp" (add-months d (if shift? -12 -1))
    "PageDown" (add-months d (if shift? 12 1))
    "Home" (start-of-week d wso)
    "End" (add-days (start-of-week d wso) 6)
    nil))

(defn- parse-hh-mm
  [s]
  (when-let [[_ h m] (and (string? s) (re-matches #"(\d{1,2}):(\d{2})" s))]
    [(js/parseInt h 10) (js/parseInt m 10)]))

(defn- ->hh-mm
  [^js d]
  (str (util/zero-pad (.getHours d)) ":" (util/zero-pad (.getMinutes d))))

(defn- with-time
  [^js d hh-mm]
  (let [[h m] (or (parse-hh-mm hh-mm) [0 0])]
    (js/Date. (.getFullYear d) (.getMonth d) (.getDate d) h m 0 0)))

(defn- commit-value
  "The js/Date a pick of `d` stores: local midnight, or with `datetime?` the
  day at the time field's `time-value`, unless the typed text named a time
  itself (`explicit-time?`). Clamped to the years 1000-3000."
  [^js d {:keys [datetime? explicit-time? time-value]}]
  (let [d (clamp-day d)]
    (if datetime?
      (if explicit-time? d (with-time d time-value))
      (->day d))))

(defn- time-commit-value
  "The js/Date to store when the time field commits `v` (\"HH:mm\"), or nil
  when nothing changes: an invalid or unchanged time, or 00:00 (\"no time\")
  without a stored value. Without a stored value the time applies to
  `today`."
  [v ^js selected ^js today]
  (when (and (parse-hh-mm v)
             (if selected (not= v (->hh-mm selected)) (not= v "00:00")))
    (with-time (or selected today) v)))

(defn- format-preview
  "Readable echo of a parsed date, e.g. \"Thu, Dec 25\" (year and time only when useful)."
  [^js d show-time?]
  (i18n/locale-format-date
   d
   (cond-> {:weekday "short" :month "short" :day "numeric"}
     (not= (.getFullYear d) (.getFullYear (js/Date.)))
     (assoc :year "numeric")
     show-time?
     (assoc :hour "numeric" :minute "2-digit"))))

(defn- month-label
  [idx]
  (i18n/locale-format-date (js/Date. 2000 idx 1) {:month "long"}))

;; ---------------------------------------------------------------------------
;; Focus helpers

(defn- focus-day!
  "Moves DOM focus to `d`'s day button once the month containing it has
  rendered. react-day-picker adopts the focused day, so its own arrow keys
  continue from there."
  [^js root ^js d tries]
  (when (and root (pos? tries))
    (if-let [^js button (.querySelector root (str "td[data-day='" (day-key d) "']:not([data-outside]) > button"))]
      (.focus button #js {:preventScroll true})
      (js/setTimeout #(focus-day! root d (dec tries)) 16))))

(defn- focus-input!
  "Focuses the header input, retrying while the hosting popup is still
  settling its own initial focus."
  [^js root ^js input tries]
  (when (and root input (pos? tries))
    (when-not (.contains root js/document.activeElement)
      (.focus input #js {:preventScroll true}))
    (js/setTimeout #(when-not (= js/document.activeElement input)
                      (when-not (.contains root js/document.activeElement)
                        (focus-input! root input (dec tries))))
                   16)))

(def ^:private capture-opts #js {:capture true})

(defn- tabbables
  [^js root]
  (filterv (fn [^js el]
             (and (>= (.-tabIndex el) 0)
                  (not (.-disabled el))
                  (nil? (.closest el "[inert]"))
                  (pos? (.-length (.getClientRects el)))))
           (array-seq (.querySelectorAll root "button, input, select, textarea, a[href], [tabindex]"))))

(defn- wrap-tab!
  "Tab on the picker's last control moves to its first and Shift+Tab on the
  first to the last, so focus stays in the picker in every host (dropdown
  hosts trap focus without looping)."
  [^js root ^js e]
  (when root
    (let [els (tabbables root)
          [edge target] (if (.-shiftKey e) [(first els) (peek els)] [(peek els) (first els)])]
      (when (and edge (identical? edge js/document.activeElement))
        (.preventDefault e)
        (.focus target)))))

;; ---------------------------------------------------------------------------
;; Toolbar pieces

(defn stop-escape!
  "`onEscapeKeyDown` for menus opened from the picker. Radix calls it from its
  document-capture listener, before it closes the menu (which unmounts it, so
  the key never bubbles through React). Stopping it there keeps the Escape
  from also reaching window listeners, such as the property dialog's, which
  would close the whole dialog."
  [^js e]
  (.stopPropagation e))

(hsx/defc month-chip
  [{:keys [month on-change]}]
  (let [idx (.getMonth month)]
    (shui/dropdown-menu
     (shui/dropdown-menu-trigger
      {:as-child true}
      (shui/button {:variant :ghost
                    :size :sm
                    :class "ls-date-picker-chip"
                    ;; The visible month is the accessible name; "Month" is
                    ;; its description.
                    :title (t :date.picker/month-label)}
                   (month-label idx)))
     (shui/dropdown-menu-content
      {:align "start" :class "ls-date-picker-months" :onEscapeKeyDown stop-escape!}
      (for [i (range 12)]
        (shui/dropdown-menu-checkbox-item
         {:key i
          :checked (= i idx)
          :on-select #(on-change (js/Date. (.getFullYear month) i 1))}
         (month-label i)))))))

(hsx/defc year-chip
  [{:keys [month on-change]}]
  (let [year (.getFullYear month)
        [draft set-draft!] (hooks/use-state (str year))
        go-to-year! (fn [y]
                      (on-change (->month (js/Date. (max min-year (min max-year y)) (.getMonth month) 1))))]
    (hooks/use-effect!
     (fn []
       (set-draft! (str year))
       nil)
     [year])
    (shui/input
     {:class "ls-date-picker-chip ls-date-picker-year"
      :value draft
      :input-mode "numeric"
      :max-length 4
      :auto-complete "off"
      :aria-label (t :date.picker/year-label)
      :on-focus (fn [^js e] (.select (.-target e)))
      :on-click (fn [^js e] (.select (.-target e)))
      :on-change (fn [e]
                   (let [v (string/replace (util/evalue e) #"\D" "")]
                     (set-draft! v)
                     (when (= 4 (count v))
                       (go-to-year! (js/parseInt v 10)))))
      :on-key-down (fn [e]
                     (case (util/ekey e)
                       "ArrowUp" (do (util/stop e) (go-to-year! (inc year)))
                       "ArrowDown" (do (util/stop e) (go-to-year! (dec year)))
                       "Enter" (do (util/stop e) (set-draft! (str year)))
                       nil))
      :on-blur (fn [_] (set-draft! (str year)))})))

(defn- icon-button
  [{:keys [icon label on-click disabled? action]}]
  (shui/button
   {:variant :ghost
    :size :sm
    :class "ls-date-picker-icon-btn"
    :data-action action
    :title label
    :aria-label label
    :disabled disabled?
    :on-click on-click}
   (shui/tabler-icon icon {:size 15})))

;; ---------------------------------------------------------------------------
;; The combobox pieces

(hsx/defc time-row
  [{:keys [value on-change on-commit]}]
  [:div.ls-date-picker-time
   (shui/tabler-icon "clock" {:size 15 :class "opacity-60"})
   (shui/input
    {:type "time"
     :class "ls-date-picker-time-input"
     :value value
     :on-change #(on-change (util/evalue %))
     :on-blur #(on-commit (util/evalue %))
     :on-key-down (fn [e]
                    (when (= "Enter" (util/ekey e))
                      (util/stop e)
                      (on-commit (util/evalue e))))})
   (shui/button
    {:variant :ghost
     :size :sm
     :class "ls-date-picker-now"
     :on-click (fn []
                 (let [now (->hh-mm (js/Date.))]
                   (on-change now)
                   (on-commit now)))}
    (t :ui/use-current-time))])

(defn- use-typed-text
  "State of the header input: the typed text, its parse, a delayed \"can't
  read that\" flag, and `:update!`, which moves the grid to the parsed month
  while typing and back to the earlier month when the text is cleared."
  [month set-month*]
  (let [*month-before-typing (hooks/use-ref nil)
        *last-parse (hooks/use-ref nil)
        ;; Only a parse that covers the whole input counts: a partial match
        ;; ("2 weeks from today" -> "today") would preview the wrong day.
        read-date (fn [v]
                    (let [[last-v last-r] (hooks/deref *last-parse)]
                      (if (= v last-v)
                        last-r
                        (let [r (when-not (string/blank? v)
                                  (let [r (nlp/parse v)]
                                    (when (and (:full? r) (in-range? (:date r))) r)))]
                          (hooks/set-ref! *last-parse [v r])
                          r))))
        [text set-text!] (hooks/use-state "")
        [error? set-error!] (hooks/use-state false)
        parsed (read-date text)]
    ;; Show "can't read that" after a short pause instead of on every keystroke.
    (hooks/use-effect!
     (fn []
       (when (and (not (string/blank? text)) (nil? parsed))
         (let [timer (js/setTimeout #(set-error! true) 600)]
           #(js/clearTimeout timer))))
     [text parsed])
    {:text text
     :parsed parsed
     :show-error? (and error? (not (string/blank? text)) (nil? parsed))
     :fail! #(set-error! true)
     :reset! (fn [] (set-text! "") (set-error! false))
     :update! (fn [v]
                (let [r (read-date v)]
                  (when (and (string/blank? text) (not (string/blank? v)))
                    (hooks/set-ref! *month-before-typing month))
                  (set-text! v)
                  (set-error! false)
                  (cond
                    r (set-month* (:date r))
                    (string/blank? v) (some-> (hooks/deref *month-before-typing) set-month*))))}))

(defn- use-latest
  "Ref to `v` as of the latest render. Window listeners read their callbacks
  through it, so they aren't registered again on every render."
  [v]
  (let [*v (hooks/use-ref v)]
    (hooks/use-layout-effect! (fn [] (hooks/set-ref! *v v) nil))
    *v))

(defn- use-escape-clears-text!
  "Esc clears the typed text first. It must run before the popup's own Escape
  listener (Radix, document capture), so it listens on window capture."
  [input-ref typed]
  (let [*typed (use-latest typed)]
    (hooks/use-event-listener
     js/window "keydown"
     (fn [^js e]
       (let [{:keys [text update!]} (hooks/deref *typed)]
         (when (and (= "Escape" (.-key e))
                    (not (string/blank? text))
                    (some-> (hooks/deref input-ref) (= js/document.activeElement)))
           (.stopPropagation e)
           (.preventDefault e)
           (update! ""))))
     []
     capture-opts)))

(defn- use-escape-ends-footer-edit!
  "Esc in an input of the footer (the repeat frequency) ends that edit and
  returns focus to its field, as Esc in the footer's lists closes only the
  list; the field commits on blur. Window capture, to run before the popup's
  Escape listener."
  [*root]
  (hooks/use-event-listener
   js/window "keydown"
   (fn [^js e]
     (let [^js target (.-target e)
           ^js footer (some-> (hooks/deref *root) (.querySelector ".ls-date-picker-footer"))
           ^js field (when (and footer (instance? js/HTMLInputElement target) (.contains footer target))
                       (some-> (.-parentElement target) (.closest ".jtrigger")))]
       (when (and field (= "Escape" (.-key e)) (not (.-isComposing e)))
         (.stopPropagation e)
         (.preventDefault e)
         (.focus field))))
   []
   capture-opts))

(defn- use-outside-enter-commits!
  "While focus is outside the picker (mobile doesn't focus its input, so the
  keyboard stays down), Enter commits via `commit-active!`, as the old
  property picker did. Enter inside the picker, or in another popup, menu or
  list (e.g. the repeat unit list), is left alone.

  Whether or not `enabled?`, an Enter pressed while the picker was opening
  (held by `early-enter/hold!`, e.g. right after /Scheduled) commits too, up
  to when focus enters the picker."
  [enabled? *root commit-active!]
  ;; `commit-active!` is a new fn on every render.
  (let [*commit-active (use-latest commit-active!)]
    (hooks/use-effect!
     (fn []
       (let [^js root (hooks/deref *root)
             on-focus-in (fn [_] (early-enter/release!))
             untake! (early-enter/take! root #((hooks/deref *commit-active)))]
         (.addEventListener root "focusin" on-focus-in)
         (fn []
           (.removeEventListener root "focusin" on-focus-in)
           (untake!))))
     [])
    (hooks/use-event-listener
     js/window "keydown"
     (fn [^js e]
       (let [^js root (hooks/deref *root)
             ^js target (.-target e)
             ^js popup (when (instance? js/Element target)
                         (.closest target "[data-radix-popper-content-wrapper], [role='menu'], [role='listbox'], [role='dialog']"))]
         (when (and enabled? root
                    (= "Enter" (.-key e))
                    (not (.-isComposing e))
                    (not (.contains root target))
                    (or (nil? popup) (.contains popup root)))
           (util/stop e)
           ((hooks/deref *commit-active)))))
     [enabled?])))

(defn- input-key-handler
  "Header input keys: Enter commits the typed date (or the active day when
  empty); with an empty input the grid keys enter the grid at their target;
  ↓ enters the grid at the preview; PageUp/PageDown page months."
  [{:keys [typed active month wso commit! enter-grid! set-month*]}]
  (let [{:keys [text parsed fail!]} typed]
    (fn [^js e]
      (let [k (.-key e)]
        (when-not (.. e -nativeEvent -isComposing)
          (cond
            (= k "Enter")
            (do (util/stop e)
                (cond
                  (string/blank? text) (commit! active false)
                  parsed (commit! (:date parsed) (:time? parsed))
                  :else (fail!)))

            (string/blank? text)
            (when-let [target (grid-nav-target active k (.-shiftKey e) wso)]
              (util/stop e)
              (enter-grid! target))

            (= k "ArrowDown")
            (do (util/stop e) (enter-grid! active))

            (contains? #{"PageUp" "PageDown"} k)
            (do (util/stop e)
                (set-month* (add-months month (* (if (= k "PageUp") -1 1)
                                                 (if (.-shiftKey e) 12 1)))))))))))

(defn- grid-typing-handler
  "Typing while the grid has focus goes back to the header input."
  [{:keys [text update!]} input-ref]
  (fn [^js e]
    (let [k (.-key e)]
      (when (and (= 1 (count k))
                 (not= k " ")
                 (not (or (.-metaKey e) (.-ctrlKey e) (.-altKey e))))
        (util/stop e)
        (update! (str text k))
        (some-> (hooks/deref input-ref) (.focus))))))

(hsx/defc typed-header
  "Typed-date input in the icon picker's search-section shell, with the
  readable echo of the parse (or the can't-read state)."
  [{:keys [input-ref typed echo-id datetime? on-key-down]}]
  (let [{:keys [text parsed show-error? update!]} typed]
    ;; Read by the input's min-width in datepicker.css (HSX style maps don't
    ;; take custom properties).
    (hooks/use-layout-effect!
     (fn []
       (some-> ^js (hooks/deref input-ref) .-style
               (.setProperty "--ls-date-typed-chars" (str (count text))))
       nil)
     [text])
    [:div.search-section
     [:div.search-input
      (shui/tabler-icon "calendar" {:size 16 :class "ls-icon-search"})
      (shui/input
       {:ref input-ref
        :class "ls-date-picker-input"
        :value text
        :placeholder (t :ui/date-natural-language-placeholder)
        :auto-complete (if (util/chrome?) "chrome-off" "off")
        :spell-check false
        :role "combobox"
        :aria-expanded true
        :aria-autocomplete "none"
        :aria-invalid show-error?
        :aria-describedby echo-id
        :on-change #(update! (util/evalue %))
        :on-key-down on-key-down})
      (let [echo (when parsed (format-preview (:date parsed) (and datetime? (:time? parsed))))]
        [:span.ls-date-picker-echo
         (cond-> {:id echo-id
                  :aria-live "polite"
                  :data-state (cond show-error? "error" parsed "ok" :else "idle")}
           echo (assoc :title echo)
           show-error? (assoc :title (t :date/invalid-date-warning (pr-str (string/trim text)))))
         (cond
           echo [:span.ls-date-picker-echo-text echo]
           show-error? [:<>
                        (shui/tabler-icon "alert-circle" {:size 14})
                        [:span.ls-date-picker-echo-text (t :date.picker/unreadable-warning)]])])
      (when-not (string/blank? text)
        [:a.x {:on-click (fn [e]
                           (util/stop e)
                           (update! "")
                           (some-> (hooks/deref input-ref) (.focus)))}
         (shui/tabler-icon "x" {:size 14})])]]))

(hsx/defc toolbar
  "Month/year chips, prev/next month and the optional clear button."
  [{:keys [month set-month* on-clear]}]
  (let [at-start? (and (= min-year (.getFullYear month)) (zero? (.getMonth month)))
        at-end? (and (= max-year (.getFullYear month)) (= 11 (.getMonth month)))]
    [:div.ls-date-picker-toolbar {:aria-live "polite"}
     (month-chip {:month month :on-change set-month*})
     (year-chip {:month month :on-change set-month*})
     [:div.ls-date-picker-nav
      (icon-button {:icon "chevron-left"
                    :label (t :date.picker/previous-month-label)
                    :disabled? at-start?
                    :on-click #(set-month* (add-months month -1))})
      (icon-button {:icon "chevron-right"
                    :label (t :date.picker/next-month-label)
                    :disabled? at-end?
                    :on-click #(set-month* (add-months month 1))})
      (when on-clear
        (icon-button {:icon "trash"
                      :action "clear"
                      :label (t :date.picker/clear-label)
                      :on-click on-clear}))]]))

(hsx/defc day-grid
  "react-day-picker month grid: fixed six weeks with weekday header, today
  marker, the stored day selected and the typed preview highlighted."
  [{:keys [month set-month* selected-day preview wso on-pick on-key-down-capture]}]
  [:div.ls-date-picker-grid {:onKeyDownCapture on-key-down-capture}
   (shui/calendar
    {:mode "single"
     :required true
     :selected selected-day
     :month month
     :on-month-change set-month*
     :start-month (js/Date. min-year 0 1)
     :end-month (js/Date. max-year 11 31)
     :hide-navigation true
     :fixed-weeks true
     :show-outside-days true
     :week-starts-on wso
     ;; Outside days of Jan 1000 / Dec 3000 fall out of the range.
     :disabled (fn [^js d] (not (in-range? d)))
     :modifiers {:preview (when (and preview (not (same-day? preview selected-day))) preview)}
     :modifiers-class-names {:preview "is-preview"}
     :class "p-0"
     :class-names {:months "relative"
                   :month "w-full"
                   :month_caption "sr-only"
                   :month_grid "w-full border-collapse"
                   :weekdays "ls-date-picker-weekdays"
                   :weekday "ls-date-picker-weekday"
                   :weeks "ls-date-picker-weeks"
                   :week "ls-date-picker-week"
                   :day "ls-date-picker-day"
                   :day_button "ls-date-picker-day-btn"
                   :selected ""
                   :today ""
                   :outside ""
                   :disabled ""
                   :hidden "invisible"}
     :formatters {:formatWeekdayName (fn [d _] (i18n/locale-format-date d {:weekday "short"}))}
     :labels {:labelDayButton (fn [d ^js modifiers _ _]
                                (cond->> (i18n/locale-format-date d {:weekday "long" :year "numeric" :month "long" :day "numeric"})
                                  (.-today modifiers) (str (t :date.nlp/today) ", ")))
              :labelWeekday (fn [d _ _]
                              (i18n/locale-format-date d {:weekday "long"}))
              :labelGrid (fn [d _ _]
                           (i18n/locale-format-date d {:year "numeric" :month "long"}))}
     :on-day-click (fn [^js d _ _] (on-pick d))
     :on-day-key-down (fn [^js d _ ^js e]
                        ;; Enter commits the focused day once (no native click).
                        (when (= "Enter" (.-key e))
                          (util/stop e)
                          (on-pick d)))})])

;; ---------------------------------------------------------------------------
;; The combobox

(hsx/defc date-combobox
  "Combobox-style date picker.

  Options:
  - `:selected`    js/Date currently stored, or nil.
  - `:on-select`   called once per commit with a js/Date: local midnight, or
                   with the chosen time when `:datetime?`.
  - `:datetime?`   show the time row; commits carry a time.
  - `:on-clear`    when present, a trash button clears the value (receives the event).
  - `:footer`      element rendered under the grid (e.g. repeat settings).
  - `:auto-focus?` focus the header input on open (default: not on mobile).
  - `:outside-enter?` without auto focus, Enter while focus is outside the
                   picker commits the active day (property values).
  - `:id`, `:class` root element id/class."
  [{:keys [selected on-select datetime? on-clear footer auto-focus? outside-enter? id class]
    :or {auto-focus? (not (util/mobile?))}}]
  (let [*root (hooks/use-ref nil)
        *input (hooks/use-ref nil)
        today (->day (js/Date.))
        selected-day (some-> selected ->day)
        [month set-month!] (hooks/use-state (->month (or selected-day today)))
        set-month* (fn [^js d] (set-month! (->month d)))
        [time-value set-time-value!] (hooks/use-state (if (and datetime? selected) (->hh-mm selected) "00:00"))
        typed (use-typed-text month set-month*)
        preview (some-> typed :parsed :date ->day)
        active (or preview selected-day today)
        wso (week-starts-on)
        commit! (fn [^js d explicit-time?]
                  (let [value (commit-value d {:datetime? datetime? :explicit-time? explicit-time?
                                               :time-value time-value})]
                    ;; Datetime pickers stay open after a pick: show the stored
                    ;; value rather than the text that produced it.
                    ((:reset! typed))
                    (set-month* value)
                    (when (and datetime? explicit-time?)
                      (set-time-value! (->hh-mm value)))
                    (on-select value)))
        enter-grid! (fn [^js d]
                      (set-month* d)
                      (focus-day! (hooks/deref *root) d 10))]

    ;; Auto focus the header input on open.
    (hooks/use-effect!
     (fn []
       (when auto-focus?
         (js/setTimeout #(focus-input! (hooks/deref *root) (hooks/deref *input) 10) 0))
       nil)
     [])

    ;; Keep the grid on the stored value when it changes while open (datetime
    ;; stays open after a pick).
    (hooks/use-effect!
     (fn []
       (when selected-day (set-month* selected-day))
       (when (and datetime? selected) (set-time-value! (->hh-mm selected)))
       nil)
     [(some-> selected .getTime)])

    (use-escape-clears-text! *input typed)
    (use-escape-ends-footer-edit! *root)
    (use-outside-enter-commits! (and outside-enter? (not auto-focus?)) *root #(commit! active false))

    [:div.ls-date-picker
     {:id id
      :class class
      :ref *root
      ;; Keep the editor's window mousedown "outside" handler from treating
      ;; clicks in the picker as outside clicks.
      :on-mouse-down util/stop-propagation
      ;; Keys stay in the picker: the block editor (still editing under the
      ;; /Date picker popup) handles arrows, Delete, "$" and Tab (indent) on
      ;; window. Tab moves focus natively and wraps at the edges; Escape
      ;; still reaches the popup and the hosting dialog.
      :on-key-down (fn [^js e]
                     (when-not (= "Escape" (.-key e))
                       (when (= "Tab" (.-key e))
                         (wrap-tab! (hooks/deref *root) e))
                       (.stopPropagation e)))}
     (typed-header {:input-ref *input
                    :typed typed
                    :echo-id (str (or id "ls-date-picker") "-echo")
                    :datetime? datetime?
                    :on-key-down (input-key-handler {:typed typed :active active :month month :wso wso
                                                     :commit! commit! :enter-grid! enter-grid!
                                                     :set-month* set-month*})})
     (toolbar {:month month :set-month* set-month* :on-clear on-clear})
     (day-grid {:month month
                :set-month* set-month*
                :selected-day selected-day
                :preview preview
                :wso wso
                :on-pick #(commit! % false)
                :on-key-down-capture (grid-typing-handler typed *input)})
     (when datetime?
       (time-row {:value time-value
                  :on-change set-time-value!
                  :on-commit (fn [v]
                               (some-> (time-commit-value v selected today) on-select))}))
     (when footer
       [:div.ls-date-picker-footer footer])]))

;; ---------------------------------------------------------------------------
;; Repeat settings support

(defn use-recur-frequency-default!
  "The UI db has the repeat frequency's default-value reference but not its
  value block, so an unset frequency rendered empty instead of the default 1.
  Loads that block when the footer mounts without it (once loaded, the
  datoms check skips the request) and re-renders the caller."
  []
  (let [[_ set-loaded!] (hooks/use-state false)]
    (hooks/use-effect!
     (fn []
       (let [repo (state/get-current-repo)
             db (db/get-db)
             pid (:db/id (db/entity :logseq.property.repeat/recur-frequency))
             default-id (when pid
                          (some-> (first (d/datoms db :eavt pid :logseq.property/default-value)) :v))]
         (when (and default-id (empty? (d/datoms db :eavt default-id)))
           (-> (p/let [_ (db-async/<get-block repo default-id {:children? false})]
                 (set-loaded! true))
               (p/catch (fn [error]
                          (log/warn :date-picker/recur-frequency-default-load-failed
                                    {:block-id default-id :error error}))))))
       nil)
     [])))

;; ---------------------------------------------------------------------------
;; Editor `/Date picker` command

(hsx/defc date-picker
  [dom-id format]
  (let [selected-date (state/use-sub :date-picker/date)
        select-handler! (hooks/use-callback
                         (fn [^js d]
                           (when-let [^js d (or d selected-date)]
                             (let [journal (date/js-date->journal-title (date/js-date->goog-date d))]
                               ;; similar to page reference
                               (editor-handler/insert-command! dom-id
                                                               (page-ref/->page-ref journal)
                                                               format
                                                               {:command :page-ref})
                               (state/clear-editor-action!)
                               (reset! commands/*current-command nil)
                               (state/set-state! :date-picker/date d))))
                         [dom-id format selected-date])]
    ;; With focus still in the block editor (mobile doesn't focus the picker
    ;; input), Enter inserts the remembered date, as before.
    (hooks/use-event-listener
     js/window "keydown"
     (fn [^js e]
       (when (and (= "Enter" (.-key e))
                  (not (.-isComposing e))
                  (some-> (state/get-input) (= (.-target e))))
         (util/stop e)
         (select-handler! (or selected-date (js/Date.)))))
     [select-handler! selected-date])
    [:div#date-time-picker.ls-editor-date-picker
     (date-combobox {:selected selected-date
                     :on-select select-handler!})]))
