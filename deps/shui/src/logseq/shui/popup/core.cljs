(ns logseq.shui.popup.core
  (:require [dommy.core :as d]
            [io.factorhouse.hsx.core :as hsx]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.popup.scrollbar :as scrollbar]
            [logseq.shui.util :as util :refer [use-atom]]
            [medley.core :as medley]))

;; ui
(def button (util/lsui-wrap "Button"))
(def popover (util/lsui-wrap "Popover"))
(def popover-trigger (util/lsui-wrap "PopoverTrigger"))
(def popover-content (util/lsui-wrap "PopoverContent"))
(def popover-arrow (util/lsui-wrap "PopoverArrow"))
(def popover-close (util/lsui-wrap "PopoverClose"))
(def popover-remove-scroll (util/lsui-wrap "PopoverRemoveScroll"))
(def dropdown-menu (util/lsui-wrap "DropdownMenu"))
(def dropdown-menu-trigger (util/lsui-wrap "DropdownMenuTrigger"))
(def dropdown-menu-content (util/lsui-wrap "DropdownMenuContent"))
(def dropdown-menu-arrow (util/lsui-wrap "DropdownMenuArrow"))
(def dropdown-menu-group (util/lsui-wrap "DropdownMenuGroup"))
(def dropdown-menu-item (util/lsui-wrap "DropdownMenuItem"))
(def dropdown-menu-checkbox-item (util/lsui-wrap "DropdownMenuCheckboxItem"))
(def dropdown-menu-radio-group (util/lsui-wrap "DropdownMenuRadioGroup"))
(def dropdown-menu-radio-item (util/lsui-wrap "DropdownMenuRadioItem"))
(def dropdown-menu-label (util/lsui-wrap "DropdownMenuLabel"))
(def dropdown-menu-separator (util/lsui-wrap "DropdownMenuSeparator"))
(def dropdown-menu-shortcut (util/lsui-wrap "DropdownMenuShortcut"))
(def dropdown-menu-portal (util/lsui-wrap "DropdownMenuPortal"))
(def dropdown-menu-sub (util/lsui-wrap "DropdownMenuSub"))
(def dropdown-menu-sub-content (util/lsui-wrap "DropdownMenuSubContent"))
(def dropdown-menu-sub-trigger (util/lsui-wrap "DropdownMenuSubTrigger"))

;; {:id :open? false :content nil :position [0 0] :root-props nil :content-props nil}
(defonce ^:private *popups (atom []))
(defonce ^:private *id (atom 0))
(defonce ^:private gen-id #(reset! *id (inc @*id)))
(def *opened-sub-menus (atom #{}))

(defn get-popup
  [id]
  (when id
    (some->> (medley/indexed @*popups)
             (filter #(= id (:id (second %)))) (first))))

(defn get-popups [] @*popups)
(defn get-last-popup [] (last @*popups))

(defn upsert-popup!
  [config]
  (when-let [id (:id config)]
    (if-let [[index config'] (get-popup id)]
      (swap! *popups assoc index (merge config' config))
      (swap! *popups conj config)) id))

(defn update-popup!
  [id ks val]
  (when-let [[index config] (get-popup id)]
    (let [ks (if (coll? ks) ks [ks])
          config (if (nil? val)
                   (medley/dissoc-in config ks)
                   (assoc-in config ks val))]
      (swap! *popups assoc index config))))

(defn detach-popup!
  [id]
  (let [[index config] (get-popup id)]
    (when index
      (swap! *popups #(->> % (medley/remove-nth index) (vec)))
      (let [{:keys [auto-focus? target trigger-id]} config]
        (when (and auto-focus? target)
          (when-let [target (if trigger-id (js/document.getElementById trigger-id) target)]
            (d/add-class! target "ls-popup-closed")
            (.focus target)))))))

(defn show!
  "`:target` names the element a popup belongs to when `event` is a position
  vector rather than an element or a mouse event (e.g. the editing input for
  caret popups); it decides the popup's `[data-popup-boundary]`."
  [^js event content & {:keys [id as-mask? as-dropdown? as-content?
                               focus-trigger? align root-props content-props
                               on-before-hide on-after-hide trigger-id target] :as opts}]
  (let [id (or id (gen-id))
        *target (volatile! nil)
        browser-event (or (some-> event .-nativeEvent) event)
        position (cond
                   (vector? event) event

                   (or (and (exists? js/MouseEvent)
                            (instance? js/MouseEvent browser-event))
                       (instance? js/goog.events.BrowserEvent event))
                   (do (vreset! *target (.-target browser-event))
                       [(.-clientX event) (.-clientY event)])

                   (and (exists? js/Element)
                        (instance? js/Element event))
                   (let [^js rect (.getBoundingClientRect event)
                         left (.-left rect)
                         width (.-width rect)
                         height (.-height rect)
                         bottom (.-bottom rect)]
                     (vreset! *target event)
                     [(+ left (case (keyword align)
                                :start 0
                                :end width
                                (/ width 2)))
                      (- (- bottom height)
                        ;; minus default offset
                         (if as-mask? 6 0))
                      width (if as-mask? 1 height)])
                   (and (vector event) (= (count event) 2) (every? integer? event))
                   event
                   :else [0 0])]
    (some-> @*target (d/set-attr! "data-popup-active" (if (keyword? id) (name id) (str id))))
    (let [on-before-hide (fn [^js e]
                           (when-let [^js trigger (and (not (false? focus-trigger?))
                                                       (some-> @*target (.closest "[tabindex='0']")))]
                             (js/setTimeout #(.focus trigger) 16))
                           (some-> on-before-hide (apply [e])))]
      (upsert-popup!
       (merge opts
              {:id id :target (or (deref *target) target)
               :trigger-id trigger-id
               :open? true :content content :position position
               :as-dropdown? as-dropdown?
               :as-content? as-content?
               :root-props root-props
               :on-before-hide on-before-hide
               :on-after-hide on-after-hide
               :content-props (cond-> content-props
                                (not (nil? align))
                                (assoc :align (name align)))})))))

(defn hide!
  ([] (when-let [id (some-> (get-popups) (last) :id)] (hide! id 0)))
  ([id] (hide! id 0 {}))
  ([id delay] (hide! id delay {}))
  ([id delay {:keys [_all? ^js event]}]
   (when-let [popup (get-popup id)]
     (let [config (last popup)
           target (:target config)
           f (fn []
               (detach-popup! id)
               (some-> (:on-after-hide config) (apply [])))]
       (when (not (false? (some-> (:on-before-hide config) (apply [event]))))
         (some-> target (d/remove-attr! "data-popup-active"))
         (if (and (number? delay) (> delay 0))
           (js/setTimeout f delay)
           (f)))))))

(defn hide-all!
  []
  (doseq [{:keys [id]} @*popups]
    (hide! id 0 {:all? true})))

(defn popup-boundary
  "The `[data-popup-boundary]` a popup anchored at `el` has to stay in. A popup
  opened from inside another popup inherits that popup's boundary."
  [^js el]
  (loop [^js el el
         seen #{}]
    (when el
      (or (.closest el "[data-popup-boundary]")
          (let [owner-id (some-> (.closest el "[data-popup-id]")
                                 (.getAttribute "data-popup-id"))]
            (when (and owner-id (not (contains? seen owner-id)))
              (recur (some->> @*popups
                              (some #(when (= owner-id (str (:id %))) %))
                              :target)
                     (conj seen owner-id))))))))

(def ^:private min-popup-room
  "Below this much room on its better side a popup is too cramped to use."
  160)

(defn- popup-side
  "Which side of its anchor (`y`, `height`) a popup opens on, given the room
  between `top` and `bottom`: below when there is plenty of room there, above
  when there is more room above by `flip-margin` or too little below to be
  usable. A dialog body is short, so it flips with a smaller margin than the
  window does."
  [[top bottom] y height flip-margin]
  (let [above (- y top)
        below (- bottom (+ y height))]
    (cond
      (> below 280) "bottom"
      (> (- above below) flip-margin) "top"
      (and (< below min-popup-room) (> above below)) "top"
      :else "bottom")))

(defn- roomy-boundary
  "`boundary` when a popup anchored at `y`/`height` has usable room inside it
  on at least one side; otherwise nil, so a popup in a cramped window may
  overlap the footer rather than shrink to a sliver."
  [^js boundary y height]
  (when boundary
    (let [rect (.getBoundingClientRect boundary)]
      (when (>= (max (- y (.-top rect))
                     (- (.-bottom rect) (+ y height)))
                min-popup-room)
        boundary))))

(defonce ^:private *escape-events (js/WeakSet.))

(defn escape-handled?
  "Whether a popup consumed this Escape keydown, so the dialog it was opened
  from must leave it alone: a popup handled it (caret popups keep focus in
  the editor), or it was pressed inside one (e.g. a Radix select menu)."
  [^js e]
  (or (.has *escape-events e)
      (and (.-defaultPrevented e)
           (let [target (.-target e)]
             (and (some? target)
                  (fn? (.-closest target))
                  (some? (.closest target "[data-radix-popper-content-wrapper]")))))))

(defn escape-pending?
  "For Escape handlers that run before popups see the key (document capture
  phase): whether an open popup is about to take it, so the handler should
  leave it to the popup."
  [^js e]
  (or (boolean (some #(not (false? (:open? %))) @*popups))
      (let [target (.-target e)]
        (and (some? target)
             (fn? (.-closest target))
             (some? (.closest target "[data-radix-popper-content-wrapper]"))))))

(hsx/defc x-popup
  [{:keys [id open? content position as-dropdown? as-content? force-popover?
           auto-side? as-mask? _auto-focus? target root-props content-props
           _on-before-hide _on-after-hide]
    :as _props}]
  (when-let [[x y _ height] position]
    (let [popup-root (if (not force-popover?) dropdown-menu popover)
          popup-trigger (if (not force-popover?) dropdown-menu-trigger popover-trigger)
          popup-content (if (not force-popover?) dropdown-menu-content popover-content)
          ;; A container can mark itself as the area its popups must stay in
          ;; (e.g. a dialog body above its footer). The popup then sizes,
          ;; flips and shifts against it instead of the window.
          ^js boundary (roomy-boundary (popup-boundary target) y height)
          auto-side-fn (fn []
                         (if boundary
                           (let [rect (.getBoundingClientRect boundary)]
                             (popup-side [(.-top rect) (.-bottom rect)] y height 40))
                           (popup-side [0 js/window.innerHeight] y height 100)))
          auto-side? (if (boolean? auto-side?) auto-side? true)
          content-props (cond-> (assoc content-props :data-popup-id (str id))
                          (and (not as-mask?) auto-side?) (assoc :side (auto-side-fn))
                          (and boundary (not (contains? content-props :collision-boundary)))
                          (assoc :collision-boundary boundary
                                 :collision-padding 8))
          handle-key-escape! (fn [^js e]
                               (.add *escape-events e)
                               (when-not (false? (some-> content-props (:onEscapeKeyDown) (apply [e])))
                                 (hide! id 1 {:event e})))
          handle-pointer-outside! (fn [^js e]
                                    (when-not (false? (some-> content-props (:onPointerDownOutside) (apply [e])))
                                      (hide! id 1 {:event e})))]
      (popup-root
       (merge root-props {:open open?})
       (popup-trigger
        {:as-child true}
        (button {:class "overflow-hidden fixed p-0 opacity-0"
                 :style {:height (if (and (number? height)
                                          (> height 0))
                                   height 1)
                         :width 1
                         :top y
                         :left x}} ""))
       (let [content-props (cond-> (merge content-props {:onEscapeKeyDown handle-key-escape!
                                                         :onPointerDownOutside handle-pointer-outside!})
                             as-mask?
                             (assoc :data-as-mask true)

                             (and (not force-popover?)
                                  (not as-dropdown?))
                             (assoc :on-key-down (fn [^js e]
                                                   (some-> content-props :on-key-down (apply [e]))
                                                   (set! (. e -defaultPrevented) true))
                                    :on-pointer-move #(set! (. % -defaultPrevented) true)))
             content (if (fn? content)
                       (content (cond-> {:id id}
                                  as-content?
                                  (assoc :content-props content-props))) content)]
         (if as-content?
           content
           (popup-content content-props content)))))))

(hsx/defc install-popups
  []
  (let [[popups _set-popups!] (use-atom *popups)]
    (hooks/use-effect! scrollbar/install! [])
    [:<>
     (for [config popups
           :when (and (map? config) (:id config) (not (:all? config)))]
       ^{:key (:id config)}
       [x-popup config])]))
