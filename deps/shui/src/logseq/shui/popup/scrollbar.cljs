(ns logseq.shui.popup.scrollbar
  "Overlay scrollbars for popups.

  Scrollers inside a Radix popper (popover, dropdown, combobox) hide the
  native bar (see `div[data-radix-popper-content-wrapper]` in shui.css), so
  nothing reserves a gutter and rows keep the same inset on both sides. This
  draws a thin thumb over the scroller's edge while it is hovered, scrolled
  or dragged. The thumb lives in the popper wrapper, which is positioned and
  never scrolls, so it neither scrolls with the list nor adds to its overflow.")

(def ^:private popper-selector "[data-radix-popper-content-wrapper]")
(def ^:private thumb-class "ui__overlay-scrollbar")
(def ^:private edge-inset 2)
(def ^:private min-thumb-size 24)
(def ^:private idle-ms 900)

(defonce ^:private *state
  (atom {:scroller nil
         :hovered? false
         :drag nil
         :hide-timer nil
         :frame nil
         :observers nil}))

(defn- axis-props
  [axis]
  (if (= axis :y)
    {:client "clientHeight" :scroll-size "scrollHeight" :scroll-pos "scrollTop"
     :size-style "height" :overflow "overflowY" :pointer "clientY"}
    {:client "clientWidth" :scroll-size "scrollWidth" :scroll-pos "scrollLeft"
     :size-style "width" :overflow "overflowX" :pointer "clientX"}))

(defn- scrollable?
  [^js el axis]
  (let [{:keys [client scroll-size overflow]} (axis-props axis)
        style (js/getComputedStyle el)
        overflow-value (aget style overflow)]
    (and (contains? #{"auto" "scroll"} overflow-value)
         (> (aget el scroll-size) (inc (aget el client))))))

(defn- scroller-for
  "Nearest scrollable ancestor of `el` inside its popper wrapper."
  [^js el]
  (when-let [wrapper (some-> el (.closest popper-selector))]
    (loop [^js node el]
      (cond
        (or (nil? node) (identical? node wrapper)) nil
        (or (scrollable? node :y) (scrollable? node :x)) node
        :else (recur (.-parentElement node))))))

(defn- ensure-thumb!
  [^js wrapper axis]
  (let [selector (str ":scope > ." thumb-class "[data-axis=\"" (name axis) "\"]")]
    (or (.querySelector wrapper selector)
        (let [thumb (js/document.createElement "div")]
          (set! (.-className thumb) thumb-class)
          (.setAttribute thumb "data-axis" (name axis))
          (.setAttribute thumb "aria-hidden" "true")
          (.appendChild wrapper thumb)
          thumb))))

(defn- wrapper-thumbs
  [^js scroller]
  (when-let [wrapper (some-> scroller (.closest popper-selector))]
    {:wrapper wrapper
     :y (ensure-thumb! wrapper :y)
     :x (ensure-thumb! wrapper :x)}))

(defn- set-visible!
  [^js thumb visible?]
  (when thumb
    (if visible?
      (.setAttribute thumb "data-visible" "")
      (.removeAttribute thumb "data-visible"))))

(defn- thumb-geometry
  "Track length, thumb length and thumb offset along `axis`, in px."
  [^js scroller axis]
  (let [{:keys [client scroll-size scroll-pos]} (axis-props axis)
        client-size (aget scroller client)
        content-size (aget scroller scroll-size)
        track (- client-size (* 2 edge-inset))
        size (min track (max min-thumb-size (* track (/ client-size content-size))))
        max-scroll (- content-size client-size)
        progress (if (pos? max-scroll) (/ (aget scroller scroll-pos) max-scroll) 0)]
    {:track track
     :size size
     :offset (* (- track size) (min 1 (max 0 progress)))}))

(defn- place-thumb!
  [^js thumb ^js scroller ^js wrapper axis]
  (let [visible? (scrollable? scroller axis)]
    (if-not visible?
      (set-visible! thumb false)
      (let [rect (.getBoundingClientRect scroller)
            origin (.getBoundingClientRect wrapper)
            {:keys [size offset]} (thumb-geometry scroller axis)
            ;; Padding-box edges of the scroller, relative to the wrapper.
            left (- (+ (.-left rect) (.-clientLeft scroller)) (.-left origin))
            top (- (+ (.-top rect) (.-clientTop scroller)) (.-top origin))
            thickness (.-offsetWidth thumb)
            [x y] (if (= axis :y)
                    [(- (+ left (.-clientWidth scroller)) edge-inset thickness)
                     (+ top edge-inset offset)]
                    [(+ left edge-inset offset)
                     (- (+ top (.-clientHeight scroller)) edge-inset (.-offsetHeight thumb))])
            style (.-style thumb)]
        (aset style (:size-style (axis-props axis)) (str size "px"))
        (set! (.-transform style) (str "translate(" x "px," y "px)"))
        (set-visible! thumb true)))))

(defn- disconnect-observers!
  []
  (doseq [^js o (:observers @*state)]
    (.disconnect o))
  (swap! *state assoc :observers nil))

(defn- update!
  []
  (swap! *state assoc :frame nil)
  (let [{:keys [scroller]} @*state]
    (if-not (some-> ^js scroller .-isConnected)
      (do (disconnect-observers!)
          (swap! *state assoc :scroller nil :hovered? false :drag nil))
      (let [{:keys [wrapper x y]} (wrapper-thumbs scroller)]
        (place-thumb! y scroller wrapper :y)
        (place-thumb! x scroller wrapper :x)))))

(defn- schedule-update!
  []
  (when-not (:frame @*state)
    (swap! *state assoc :frame (js/requestAnimationFrame update!))))

(defn- hide-thumbs!
  [^js scroller]
  (when-let [wrapper (some-> scroller (.closest popper-selector))]
    (doseq [^js thumb (.querySelectorAll wrapper (str ":scope > ." thumb-class))]
      (set-visible! thumb false))))

(defn- clear-hide-timer!
  []
  (some-> (:hide-timer @*state) js/clearTimeout)
  (swap! *state assoc :hide-timer nil))

(defn- schedule-hide!
  []
  (clear-hide-timer!)
  (swap! *state assoc :hide-timer
         (js/setTimeout
          (fn []
            (let [{:keys [scroller hovered? drag]} @*state]
              (when-not (or hovered? drag)
                (hide-thumbs! scroller))))
          idle-ms)))

(defn- observe!
  "Keep the thumb in step while the list filters or the popup resizes."
  [^js scroller]
  (let [resize (js/ResizeObserver. schedule-update!)
        mutation (js/MutationObserver. schedule-update!)]
    (.observe resize scroller)
    (some->> (.-firstElementChild scroller) (.observe resize))
    (.observe mutation scroller #js {:childList true :subtree true})
    (swap! *state assoc :observers [resize mutation])))

(defn- activate!
  [^js scroller]
  (let [current (:scroller @*state)]
    (when-not (identical? current scroller)
      (when current (hide-thumbs! current))
      (disconnect-observers!)
      (swap! *state assoc :scroller scroller)
      (observe! scroller))
    (schedule-update!)))

(defn- thumb-axis
  [^js el]
  (when (and el (.. el -classList (contains thumb-class)))
    (keyword (.getAttribute el "data-axis"))))

(defn- on-scroll
  [^js e]
  (let [target (.-target e)]
    (when (and (instance? js/Element target)
               (.closest target popper-selector))
      (activate! target)
      (when-not (:hovered? @*state)
        (schedule-hide!)))))

(defn- on-pointer-over
  [^js e]
  (let [target (.-target e)
        {:keys [scroller drag]} @*state]
    (when-not drag
      (cond
        (thumb-axis target)
        (do (swap! *state assoc :hovered? true)
            (clear-hide-timer!))

        (some-> target (.closest popper-selector))
        (if-let [scroller' (scroller-for target)]
          (do (swap! *state assoc :hovered? true)
              (clear-hide-timer!)
              (activate! scroller'))
          (do (swap! *state assoc :hovered? false)
              (when scroller (schedule-hide!))))

        (:hovered? @*state)
        (do (swap! *state assoc :hovered? false)
            (schedule-hide!))))))

(defn- on-pointer-down
  [^js e]
  (when-let [axis (thumb-axis (.-target e))]
    (when-let [^js scroller (:scroller @*state)]
      ;; Keep focus in the combobox input and keep Radix from treating the
      ;; press as outside the popup.
      (.preventDefault e)
      (.stopPropagation e)
      (.setPointerCapture (.-target e) (.-pointerId e))
      (.setAttribute (.-target e) "data-dragging" "")
      (let [{:keys [pointer scroll-pos]} (axis-props axis)]
        (swap! *state assoc :drag {:axis axis
                                   :start (aget e pointer)
                                   :start-scroll (aget scroller scroll-pos)})))))

(defn- on-pointer-move
  [^js e]
  (when-let [{:keys [axis start start-scroll]} (:drag @*state)]
    (when-let [^js scroller (:scroller @*state)]
      (let [{:keys [pointer client scroll-size scroll-pos]} (axis-props axis)
            {:keys [track size]} (thumb-geometry scroller axis)
            max-scroll (- (aget scroller scroll-size) (aget scroller client))
            free-track (- track size)]
        (when (pos? free-track)
          (aset scroller scroll-pos
                (+ start-scroll (* (- (aget e pointer) start) (/ max-scroll free-track)))))))))

(defn- on-pointer-up
  [^js e]
  (when (:drag @*state)
    (swap! *state assoc :drag nil)
    (some-> (.-target e) (.removeAttribute "data-dragging"))
    (schedule-hide!)))

(defn install!
  "Installs the document listeners once; returns an uninstall fn."
  []
  (let [listeners [["scroll" on-scroll #js {:capture true :passive true}]
                   ["pointerover" on-pointer-over #js {:passive true}]
                   ["pointerdown" on-pointer-down #js {:capture true}]
                   ["pointermove" on-pointer-move #js {:passive true}]
                   ["pointerup" on-pointer-up #js {:capture true}]
                   ["pointercancel" on-pointer-up #js {:capture true}]]]
    (doseq [[event f opts] listeners]
      (.addEventListener js/document event f opts))
    (fn []
      (doseq [[event f opts] listeners]
        (.removeEventListener js/document event f opts))
      (disconnect-observers!)
      (clear-hide-timer!))))
